const formats = @import("../graph/format.zig");
const objects = @import("objects.zig");
const vbap = @import("vbap.zig");

/// A compiled source edge borrowing a control-thread-owned speaker setup.
/// The stream producer validates object blocks against this exact setup.
pub const SpeakerInput = struct {
    renderer: *const vbap.Renderer,
    bed_layout: ?formats.Layout,
    routes: [formats.max_channels]usize,

    pub fn init(renderer: *const vbap.Renderer, bed_layout: ?formats.Layout) !SpeakerInput {
        return .{
            .renderer = renderer,
            .bed_layout = bed_layout,
            .routes = if (bed_layout) |layout| try renderer.bedRoutes(layout) else @splat(0),
        };
    }

    pub fn prepare(self: *const SpeakerInput, block: objects.Block) !Prepared {
        if (block.bed) |bed| {
            const expected = self.bed_layout orelse return error.UnexpectedBed;
            if (!expected.eql(&bed.layout)) return error.UnexpectedBed;
        }
        try block.validate();
        return .{ .input = self, .block = block };
    }

    pub const Prepared = struct {
        input: *const SpeakerInput,
        block: objects.Block,
    };
};

pub const Source = union(enum) {
    pcm: []const f32,
    objects: SpeakerInput.Prepared,
    binaural: BinauralInput.Prepared,
    ambisonics: AmbisonicInput.Prepared,
    ambisonic_binaural: AmbisonicBinauralInput.Prepared,
};

const ambisonics = @import("ambisonics.zig");

/// First- through fourth-order HOA uses an explicit ACN/SN3D contract, not a
/// count-based guess. Other encodings must normalize/reorder before this edge.
pub const AmbisonicInput = struct {
    layout: formats.Layout,
    matrix: ambisonics.DecodeMatrix,

    pub fn init(order: u8, layout: formats.Layout, calibration: []const vbap.Calibration) !AmbisonicInput {
        if (!layout.valid() or (calibration.len != 0 and calibration.len != layout.channels()))
            return error.InvalidSpeakerLayout;
        var speakers: [formats.max_channels]ambisonics.Speaker = undefined;
        for (layout.speakers(), speakers[0..layout.channels()], 0..) |channel, *speaker, i| {
            if (channel == .lfe or channel == .lfe2) {
                speaker.* = .{ .direction = @splat(0), .lfe = true };
            } else {
                const cal: vbap.Calibration = if (calibration.len == 0) .{} else calibration[i];
                speaker.* = .{ .direction = cal.direction orelse vbap.nominalIn(&layout, channel) orelse return error.MissingSpeakerGeometry };
            }
        }
        var matrix = try ambisonics.DecodeMatrix.init(order, speakers[0..layout.channels()]);
        if (calibration.len != 0) {
            for (matrix.rows[0..layout.channels()], calibration) |*row, cal| {
                if (!@import("std").math.isFinite(cal.trim) or cal.trim < 0) return error.InvalidCalibration;
                for (row) |*gain| gain.* *= cal.trim;
            }
        }
        return .{ .layout = layout, .matrix = matrix };
    }

    pub fn prepare(self: *const AmbisonicInput, frames: usize, planes: []const []const f32) !Prepared {
        if (planes.len != try ambisonics.coefficientCount(self.matrix.order)) return error.InvalidBlock;
        for (planes) |plane| if (plane.len != frames) return error.InvalidBlock;
        return .{ .input = self, .planes = planes };
    }

    pub const Prepared = struct {
        input: *const AmbisonicInput,
        planes: []const []const f32,
    };
};

pub const BinauralInput = @import("binaural.zig").Renderer;

pub const Adapter = union(enum) {
    speakers: *const SpeakerInput,
    binaural: *BinauralInput,
    ambisonics: *const AmbisonicInput,
    ambisonic_binaural: *AmbisonicBinauralInput,

    pub fn outputLayout(self: Adapter) *const formats.Layout {
        const stereo: formats.Layout = .stereo;
        return switch (self) {
            .speakers => |input| &input.renderer.layout,
            .binaural, .ambisonic_binaural => &stereo,
            .ambisonics => |input| &input.layout,
        };
    }
};

const std = @import("std");
const head_pose = @import("head_pose.zig");
const hoa_headphones = @import("ambisonic_binaural.zig");

/// A first-order HOA source edge uses the fixed virtual-speaker FIR decoder
/// and a separate projected hardware pose. HOA media time is never pose time.
pub const AmbisonicBinauralInput = struct {
    renderer: *hoa_headphones.Binaural,
    pose_provider: ?*const head_pose.HeadPoseProvider = null,
    previous_pose: head_pose.RenderPose = .{},
    end_media_frame: ?u64 = null,

    pub fn sampleRate(self: *const AmbisonicBinauralInput) u32 {
        return self.renderer.firs[0].bank.sample_rate;
    }

    pub fn prepare(self: *AmbisonicBinauralInput, first_frame: u64, frames: usize, planes: []const []const f32) !Prepared {
        _ = try std.math.add(u64, first_frame, frames);
        if (planes.len != try ambisonics.coefficientCount(self.renderer.order) or frames > self.renderer.mono.len)
            return error.InvalidBlock;
        for (planes) |plane| if (plane.len != frames) return error.InvalidBlock;
        return .{ .input = self, .first_frame = first_frame, .planes = planes };
    }

    pub const Prepared = struct {
        input: *AmbisonicBinauralInput,
        first_frame: u64,
        planes: []const []const f32,
    };

    pub fn render(self: *AmbisonicBinauralInput, prepared: Prepared, presentation_ns: ?u64, discontinuity: bool, output: []formats.Stereo) void {
        self.renderAt(prepared, head_pose.RenderTime.fromPrediction(presentation_ns), discontinuity, output);
    }

    pub fn renderAt(self: *AmbisonicBinauralInput, prepared: Prepared, time: head_pose.RenderTime, discontinuity: bool, output: []formats.Stereo) void {
        if (discontinuity or (self.end_media_frame != null and self.end_media_frame.? != prepared.first_frame)) {
            self.previous_pose = .{};
            self.renderer.reset();
        }
        self.end_media_frame = prepared.first_frame + output.len;
        const quantum = 32;
        var start: usize = 0;
        while (start < output.len) : (start += quantum) {
            const len = @min(quantum, output.len - start);
            var orientation: head_pose.Quaternion = .identity;
            if (self.pose_provider) |provider| {
                const rate = self.sampleRate();
                const midpoint = @as(u64, @intCast(start + len / 2)) * std.time.ns_per_s / rate;
                orientation = self.previous_pose.nextAt(provider, time.advance(midpoint), len, rate);
            }
            var planes: [ambisonics.max_coefficients][]const f32 = undefined;
            for (prepared.planes, planes[0..prepared.planes.len]) |source, *slice| slice.* = source[start..][0..len];
            self.renderer.process(planes[0..prepared.planes.len], output[start..][0..len], orientation) catch unreachable;
        }
    }
};
