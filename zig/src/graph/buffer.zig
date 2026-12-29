const std = @import("std");
const formats = @import("format.zig");
const Stereo = formats.Stereo;
const Format = formats.Format;
const Speaker = formats.Speaker;
const Signal = @import("port.zig").Signal;
const framesUp = @import("latency.zig").framesUp;
const src = @import("../nodes/resampler.zig");
const StereoSrc = src.Resampler(2);

pub fn stereo(samples: anytype) if (@typeInfo(@TypeOf(samples)).pointer.attrs.@"const") []const Stereo else []Stereo {
    std.debug.assert(samples.len % 2 == 0);
    return std.mem.bytesAsSlice(Stereo, std.mem.sliceAsBytes(samples));
}

pub fn interleaved(samples: anytype) if (@typeInfo(@TypeOf(samples)).pointer.attrs.@"const") []const f32 else []f32 {
    return std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(samples));
}

const ChannelMap = union(enum) {
    identity,
    fold: *const @import("../output/sink.zig").Mapper,
    mono_to_stereo,
    stereo_to_mono,
    reorder: [formats.max_channels]usize,

    fn init(source: Format, destination: Format) !ChannelMap {
        const from = source.layout.speakers();
        const to = destination.layout.speakers();
        if (std.mem.eql(Speaker, from, to)) return .identity;
        if (from.len == 1 and from[0] == .mono and std.mem.eql(Speaker, to, &.{ .front_left, .front_right })) return .mono_to_stereo;
        if (to.len == 1 and to[0] == .mono and std.mem.eql(Speaker, from, &.{ .front_left, .front_right })) return .stereo_to_mono;
        if (from.len != to.len) return error.UnsupportedLayoutConversion;
        var order: [formats.max_channels]usize = undefined;
        for (to, 0..) |speaker, i| {
            order[i] = std.mem.indexOfScalar(Speaker, from, speaker) orelse return error.UnsupportedLayoutConversion;
        }
        return .{ .reorder = order };
    }

    fn frame(self: *const ChannelMap, from: []const f32, to: []f32) void {
        switch (self.*) {
            .fold => |mapper| mapper.apply(from, to),
            .identity => @memcpy(to, from),
            .mono_to_stereo => @memset(to, from[0]),
            .stereo_to_mono => to[0] = (from[0] + from[1]) * 0.5,
            .reorder => |*order| for (to, order[0..to.len]) |*dst, i| {
                dst.* = from[i];
            },
        }
    }
};

const Hold = struct {
    rates: [2]u32,
    history: []f32,
    valid_start: ?u64 = null,
    valid_end: u64 = 0,
    channels: usize,

    fn process(self: *Hold, source: []const f32, first: u64, dest: []f32, at: u64) void {
        const channels = self.channels;
        const capacity = self.history.len / channels;
        const frames = source.len / channels;
        if (self.valid_start == null or self.valid_end != first) self.valid_start = first;
        self.valid_end = first + frames;
        for (0..frames) |i| {
            const slot: usize = @intCast((first + i) % capacity);
            @memcpy(self.history[slot * channels ..][0..channels], source[i * channels ..][0..channels]);
        }
        const oldest = @max(self.valid_start.?, self.valid_end -| capacity);
        const latency = framesUp(1, self.rates[0], self.rates[1]);
        for (0..dest.len / channels) |i| {
            const out = dest[i * channels ..][0..channels];
            const time = at + i;
            const sample: u64 = @intCast(@as(u128, time -| latency) * self.rates[0] / self.rates[1]);
            if (time < latency or sample < oldest or sample >= self.valid_end) {
                @memset(out, 0);
            } else {
                const slot: usize = @intCast(sample % capacity);
                @memcpy(out, self.history[slot * channels ..][0..channels]);
            }
        }
    }
};

/// Edge-local channel ordering, rate conversion, and latency compensation.
pub const Input = struct {
    slot: usize,
    channels_in: usize,
    channels_out: usize,
    mapping: ChannelMap,
    stereo_src: ?StereoSrc = null,
    pcm_src: ?src.Interleaved = null,
    control_src: ?Hold = null,
    src_pad: usize = 0,
    src_filled: usize = 0,
    scratch: []f32 = &.{},
    history: []f32 = &.{},
    delay_output: []f32 = &.{},
    cursor: usize = 0,
    filled: usize = 0,

    pub fn init(a: std.mem.Allocator, slot: usize, delay: usize, source: Format, destination: Format, capacity: usize, signal: Signal) !Input {
        return initMix(a, slot, delay, source, destination, capacity, signal, .exact);
    }

    pub fn initMix(a: std.mem.Allocator, slot: usize, delay: usize, source: Format, destination: Format, capacity: usize, signal: Signal, mix: @import("port.zig").Mix) !Input {
        const mapping = ChannelMap.init(source, destination) catch |err| fold: {
            if (mix != .neutral or signal != .pcm or destination.layout != .stereo) return err;
            const Mapper = @import("../output/sink.zig").Mapper;
            const mapper = try a.create(Mapper);
            mapper.* = try Mapper.init(source.layout, destination.layout, .fold_to_stereo);
            break :fold ChannelMap{ .fold = mapper };
        };
        const channels = destination.layout.channels();
        if (signal == .control and mapping != .identity) return error.UnsupportedControlLayoutConversion;
        var result: Input = .{
            .slot = slot,
            .channels_in = source.layout.channels(),
            .channels_out = channels,
            .mapping = mapping,
        };
        const src_needed = source.sample_rate != destination.sample_rate;
        if (src_needed) {
            if (signal == .control)
                result.control_src = .{
                    .rates = .{ source.sample_rate, destination.sample_rate },
                    .channels = channels,
                    .history = try a.alloc(f32, (capacity + 128) * channels),
                }
            else if (channels == 2)
                result.stereo_src = try StereoSrc.init(a, source.sample_rate, destination.sample_rate)
            else
                result.pcm_src = try src.Interleaved.init(a, source.sample_rate, destination.sample_rate, channels);
            result.src_pad = conversionDelay(source.sample_rate, destination.sample_rate, signal);
        }
        if (src_needed or mapping != .identity) result.scratch = try a.alloc(f32, capacity * channels);
        if (delay > 0) {
            result.history = try a.alloc(f32, try std.math.mul(usize, delay, channels));
            result.delay_output = try a.alloc(f32, capacity * channels);
        }
        return result;
    }

    pub fn conversionDelay(source: u32, destination: u32, signal: Signal) usize {
        if (source == destination) return 0;
        if (signal == .control) return framesUp(1, source, destination);
        return framesUp(StereoSrc.radius + 2, source, destination) + 2;
    }

    pub fn samples(self: *Input, source: Slot, frames: usize, first: u64) []const f32 {
        const input_channels = self.channels_in;
        const channels = self.channels_out;
        const count = frames * channels;
        const data = source.samples;
        const immediate = if (self.control_src) |*control| converted: {
            control.process(data, source.first_frame, self.scratch[0..count], first);
            break :converted self.scratch[0..count];
        } else if (self.stereo_src) |*converter| converted: {
            // Preserve unread interpolation history. If the graph really overruns
            // this edge, rebase explicitly on the current bounded input segment.
            const incoming_frames = data.len / input_channels;
            if (incoming_frames > converter.writableFrames()) {
                converter.reset();
                self.src_filled = 0;
            }
            var i: usize = (incoming_frames -| src.capacity) * input_channels;
            while (i < data.len) : (i += input_channels) {
                var mapped: Stereo = undefined;
                self.mapping.frame(data[i..][0..input_channels], &mapped);
                if (!converter.put(mapped)) break;
            }
            for (stereo(self.scratch[0..count])) |*out| {
                if (self.src_filled < self.src_pad) {
                    self.src_filled += 1;
                    out.* = .{ 0, 0 };
                } else out.* = converter.next() orelse .{ 0, 0 };
            }
            break :converted self.scratch[0..count];
        } else if (self.pcm_src) |*converter| converted: {
            const incoming_frames = data.len / input_channels;
            if (incoming_frames > converter.writableFrames()) {
                converter.reset();
                self.src_filled = 0;
            }
            var i: usize = (incoming_frames -| src.capacity) * input_channels;
            while (i < data.len) : (i += input_channels) {
                self.mapping.frame(data[i..][0..input_channels], converter.push() orelse break);
            }
            var j: usize = 0;
            while (j < count) : (j += channels) {
                const out = self.scratch[j..][0..channels];
                if (self.src_filled < self.src_pad) {
                    self.src_filled += 1;
                    @memset(out, 0);
                } else if (!converter.next(out)) @memset(out, 0);
            }
            break :converted self.scratch[0..count];
        } else if (self.mapping != .identity) mapped: {
            for (0..frames) |i| self.mapping.frame(data[i * input_channels ..][0..input_channels], self.scratch[i * channels ..][0..channels]);
            break :mapped self.scratch[0..count];
        } else data;
        if (self.history.len == 0) return immediate;
        for (0..frames) |i| {
            const delayed = self.delay_output[i * channels ..][0..channels];
            const saved = self.history[self.cursor..][0..channels];
            if (self.filled < self.history.len) {
                @memset(delayed, 0);
                self.filled += channels;
            } else @memcpy(delayed, saved);
            @memcpy(saved, immediate[i * channels ..][0..channels]);
            self.cursor += channels;
            if (self.cursor == self.history.len) self.cursor = 0;
        }
        return self.delay_output[0..count];
    }

    pub fn reset(self: *Input) void {
        if (self.stereo_src) |*converter| converter.reset();
        if (self.pcm_src) |*converter| converter.reset();
        if (self.control_src) |*converter| converter.valid_start = null;
        self.src_filled = 0;
        self.cursor = 0;
        self.filled = 0;
    }
};

pub const Slot = struct {
    storage: []f32,
    samples: []const f32 = &.{},
    first_frame: u64 = 0,
};
