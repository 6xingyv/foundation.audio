// SPDX-License-Identifier: LicenseRef-Mocha-1.0
const std = @import("std");
const c = @import("../../c.zig").api;

const Curve = enum { step, linear, bezier };
pub const Segment = struct {
    duration: u32,
    curve: Curve,
    from: f64,
    to: f64 = 0,
    control_db: f64 = 0,
    control_time: f64 = 0,

    pub fn value(self: Segment, x: f64) f64 {
        return switch (self.curve) {
            .step => self.from,
            .linear => self.from + (self.to - self.from) * x,
            .bezier => value: {
                // Monotonic quadratic x(t). Invert with bisection, avoiding
                // cancellation around the exactly-linear x(t) = t case.
                var lo: f64 = 0;
                var hi: f64 = 1;
                for (0..36) |_| {
                    const t = (lo + hi) * 0.5;
                    if (2 * (1 - t) * self.control_time * t + t * t < x) lo = t else hi = t;
                }
                const t = (lo + hi) * 0.5;
                break :value (1 - t) * (1 - t) * self.from + 2 * (1 - t) * t * self.control_db + t * t * self.to;
            },
        };
    }
};

const Part = struct {
    id: u32 = 0,
    parameter_rate: u32 = 0,
    default_db: f64 = 0,
    duration: u32 = 0,
    segments: std.ArrayList(Segment) = .empty,

    fn configure(param: [*c]const c.AVIAMFParamDefinition, default: c.AVRational) !Part {
        if (param == null or param.*.type != c.AV_IAMF_PARAMETER_DEFINITION_MIX_GAIN or param.*.parameter_rate == 0)
            return error.InvalidIamfGainParameter;
        return .{ .id = param.*.parameter_id, .parameter_rate = param.*.parameter_rate, .default_db = try db(default) };
    }

    fn copy(self: *Part, a: std.mem.Allocator, data: []const u8, p: *const c.AVIAMFParamDefinition) !void {
        if (p.parameter_rate != self.parameter_rate or p.duration == 0 or p.nb_subblocks == 0 or p.nb_subblocks > 65536 or
            p.subblock_size < @sizeOf(c.AVIAMFMixGain) or p.subblocks_offset < @sizeOf(c.AVIAMFParamDefinition))
            return error.InvalidIamfGainParameter;
        const range = try std.math.add(usize, p.subblocks_offset, try std.math.mul(usize, p.nb_subblocks, p.subblock_size));
        if (range > data.len or p.subblocks_offset % @alignOf(c.AVIAMFMixGain) != 0 or p.subblock_size % @alignOf(c.AVIAMFMixGain) != 0)
            return error.InvalidIamfGainParameter;
        const repeating = self.segments.items.len != 0;
        if (repeating and (p.duration != self.duration or p.nb_subblocks != self.segments.items.len))
            return error.MisalignedIamfGainMetadata;
        if (!repeating) try self.segments.ensureTotalCapacity(a, p.nb_subblocks);
        var elapsed: u32 = 0;
        for (0..p.nb_subblocks) |i| {
            const offset = p.subblocks_offset + i * p.subblock_size;
            const g: *const c.AVIAMFMixGain = @ptrCast(@alignCast(data.ptr + offset));
            const length = if (p.constant_subblock_duration == 0)
                g.subblock_duration
            else
                @min(p.duration -| elapsed, p.constant_subblock_duration);
            if (length == 0) return error.InvalidIamfGainParameter;
            var segment: Segment = .{ .duration = length, .curve = undefined, .from = try db(g.start_point_value) };
            segment.curve = switch (g.animation_type) {
                c.AV_IAMF_ANIMATION_TYPE_STEP => .step,
                c.AV_IAMF_ANIMATION_TYPE_LINEAR => .linear,
                c.AV_IAMF_ANIMATION_TYPE_BEZIER => .bezier,
                else => return error.UnsupportedIamfGainAnimation,
            };
            if (segment.curve != .step) segment.to = try db(g.end_point_value);
            if (segment.curve == .bezier) {
                segment.control_db = try db(g.control_point_value);
                segment.control_time = try rational(g.control_point_relative_time);
                if (segment.control_time < 0 or segment.control_time > 1) return error.InvalidIamfGainParameter;
            }
            if (repeating) {
                if (!std.meta.eql(segment, self.segments.items[i])) return error.MisalignedIamfGainMetadata;
            } else self.segments.appendAssumeCapacity(segment);
            elapsed = try std.math.add(u32, elapsed, length);
        }
        if (elapsed != p.duration) return error.InvalidIamfGainParameter;
        self.duration = p.duration;
    }
};

fn rational(value: c.AVRational) !f64 {
    if (value.den <= 0) return error.InvalidIamfGainParameter;
    return @as(f64, @floatFromInt(value.num)) / @as(f64, @floatFromInt(value.den));
}
fn db(value: c.AVRational) !f64 {
    const x = try rational(value);
    if (x < -128 or x > 128) return error.InvalidIamfGainParameter;
    return x;
}

pub const Gain = struct {
    element: Part = .{},
    output: Part = .{},
    samples: std.ArrayList(f32) = .empty,

    pub fn configure(presentation: *const c.AVIAMFMixPresentation, element_id: i64) !Gain {
        if (presentation.nb_submixes != 1) return error.UnsupportedIamfMultipleSubmixes;
        const mix = presentation.submixes[0] orelse return error.InvalidIamfPresentation;
        if (mix.*.nb_elements != 1) return error.UnsupportedIamfMultipleElements;
        const entry = mix.*.elements[0] orelse return error.InvalidIamfPresentation;
        if (entry.*.audio_element_id != element_id) return error.InvalidIamfPresentation;
        const element = try Part.configure(entry.*.element_mix_config, entry.*.default_mix_gain);
        const output = try Part.configure(mix.*.output_mix_config, mix.*.default_mix_gain);
        return .{ .element = element, .output = output };
    }

    pub fn readPacket(self: *Gain, a: std.mem.Allocator, packet: *const c.AVPacket) !void {
        if (c.av_packet_get_side_data(packet, c.AV_PKT_DATA_IAMF_DEMIXING_INFO_PARAM, null) != null or
            c.av_packet_get_side_data(packet, c.AV_PKT_DATA_IAMF_RECON_GAIN_INFO_PARAM, null) != null)
            return error.UnsupportedIamfScalableLayers;
        var length: usize = 0;
        const ptr = c.av_packet_get_side_data(packet, c.AV_PKT_DATA_IAMF_MIX_GAIN_PARAM, &length);
        if (ptr == null) return;
        // The pinned FFmpeg IAMF demuxer exposes only the most recent
        // mix-gain parameter per packet. When distinct element/output gains
        // may be present together, a visible value cannot prove the other
        // was not dropped. Never silently substitute its default.
        if (self.element.id != self.output.id) return error.UnsupportedIamfConcurrentGainParameters;
        if (length < @sizeOf(c.AVIAMFParamDefinition)) return error.InvalidIamfGainParameter;
        const p: *const c.AVIAMFParamDefinition = @ptrCast(@alignCast(ptr));
        if (p.type != c.AV_IAMF_PARAMETER_DEFINITION_MIX_GAIN) return error.InvalidIamfGainParameter;
        var recognized = false;
        if (p.parameter_id == self.element.id) {
            recognized = true;
            try self.element.copy(a, ptr[0..length], p);
        }
        if (p.parameter_id == self.output.id) {
            recognized = true;
            try self.output.copy(a, ptr[0..length], p);
        }
        if (!recognized) return error.UnsupportedIamfGainParameter;
    }

    pub fn unit(self: *Gain, allocator: std.mem.Allocator, rate: u32, coded_frames: usize, beginning: usize, frames: usize) ![]const f32 {
        try self.samples.resize(allocator, frames);
        const samples = self.samples.items;
        @memset(samples, 1);
        try applyPart(self.element, samples, rate, coded_frames, beginning);
        try applyPart(self.output, samples, rate, coded_frames, beginning);
        return samples;
    }

    pub fn finishUnit(self: *Gain) void {
        self.element.segments.clearRetainingCapacity();
        self.output.segments.clearRetainingCapacity();
    }

    pub fn close(self: *Gain, a: std.mem.Allocator) void {
        self.element.segments.deinit(a);
        self.output.segments.deinit(a);
        self.samples.deinit(a);
    }
};

fn applyPart(part: Part, samples: []f32, rate: u32, coded_frames: usize, beginning: usize) !void {
    if (part.segments.items.len == 0) {
        const scale: f32 = @floatCast(std.math.pow(f64, 10, part.default_db / 20));
        for (samples) |*sample| sample.* *= scale;
        return;
    }
    if (@as(u64, part.duration) * rate != @as(u64, part.parameter_rate) * coded_frames)
        return error.UnsupportedIamfGainDuration;
    var segment_index: usize = 0;
    var start: u64 = 0;
    for (samples, beginning..) |*sample, i| {
        const at = @as(u64, i) * part.parameter_rate;
        while (true) {
            const segment = part.segments.items[segment_index];
            const span = @as(u64, segment.duration) * rate;
            if (at < start + span) {
                const x = @as(f64, @floatFromInt(at - start)) / @as(f64, @floatFromInt(span));
                sample.* *= @floatCast(std.math.pow(f64, 10, segment.value(x) / 20));
                break;
            }
            start += span;
            segment_index += 1;
            if (segment_index == part.segments.items.len) return error.InvalidIamfGainParameter;
        }
    }
}

test "IAMF linear curve is interpolated in dB with packet trim accounted for" {
    var part: Part = .{ .parameter_rate = 48000, .duration = 4 };
    defer part.segments.deinit(std.testing.allocator);
    try part.segments.append(std.testing.allocator, .{ .from = -20, .to = 0, .curve = .linear, .duration = 4 });
    var gains = [_]f32{ 1, 1, 1 };
    try applyPart(part, &gains, 48000, 4, 1);
    for (gains, [_]f32{ 0.17782794, 0.31622777, 0.56234133 }) |value, expected|
        try std.testing.expectApproxEqAbs(expected, value, 0.00001);
}
