const std = @import("std");
const formats = @import("../graph/format.zig");
const objects = @import("../spatial/objects.zig");
const ambisonics = @import("../spatial/ambisonics.zig");

/// Maximum frames in a PCM / HOA packet offered to a normal Scene slot.
pub const max_pcm_scene_frames: usize = 8192;

pub const Format = union(enum) {
    pcm: formats.Layout,
    /// Channel-based multichannel recording. Storage remains interleaved PCM;
    /// roles are physical speaker feeds, never synthesized object metadata.
    channel_bed: formats.Layout,
    objects: ObjectFormat,
    ambisonics: AmbisonicFormat,
};

pub const ObjectFormat = struct {
    bed_layout: ?formats.Layout = null,
    maximum_objects: usize,
};

pub const AmbisonicFormat = struct {
    order: u8,
    // Other normalizations/orderings must be converted explicitly upstream.
    normalization: enum { acn_sn3d } = .acn_sn3d,
};

pub const Pcm = struct {
    layout: formats.Layout,
    interleaved: []const f32,
};

pub const Ambisonics = struct {
    format: AmbisonicFormat,
    planes: []const []const f32,
};

pub const Payload = union(enum) {
    pcm: Pcm,
    objects: objects.Block,
    ambisonics: Ambisonics,
};

/// A decoder lends this block to one consumer until its next decode/seek or
/// release. Transfer across a thread boundary requires copying the backing
/// planes/keys or retaining a lease; pointers into AVFrame are not transferable.
pub const Block = struct {
    sample_rate: u32,
    first_media_frame: u64,
    frames: usize,
    discontinuity: bool = false,
    payload: Payload,

    pub fn validate(self: Block, format: Format) !void {
        if (self.sample_rate < 8000 or self.sample_rate > 384000) return error.InvalidSampleRate;
        _ = try std.math.add(u64, self.first_media_frame, self.frames);
        switch (format) {
            .pcm, .channel_bed => |layout| {
                if (self.payload != .pcm or !layout.valid()) return error.MismatchedDecodedFormat;
                const pcm = self.payload.pcm;
                if (!pcm.layout.valid() or !layout.eql(&pcm.layout)) return error.MismatchedDecodedFormat;
                if (pcm.interleaved.len != try std.math.mul(usize, self.frames, layout.channels()))
                    return error.InvalidDecodedBlock;
            },
            .objects => |expected| {
                if (self.payload != .objects) return error.MismatchedDecodedFormat;
                const scene = self.payload.objects;
                if (scene.first_frame != self.first_media_frame or scene.frames != self.frames or
                    scene.planes.len > expected.maximum_objects) return error.InvalidDecodedBlock;
                try scene.validate();
                if (scene.bed) |bed| {
                    const layout = expected.bed_layout orelse return error.MismatchedDecodedFormat;
                    if (!layout.valid() or !layout.eql(&bed.layout)) return error.MismatchedDecodedFormat;
                }
            },
            .ambisonics => |expected| {
                if (self.payload != .ambisonics) return error.MismatchedDecodedFormat;
                const signal = self.payload.ambisonics;
                if (signal.format.order != expected.order or signal.format.normalization != expected.normalization)
                    return error.MismatchedDecodedFormat;
                if (signal.planes.len != try ambisonics.coefficientCount(expected.order)) return error.InvalidDecodedBlock;
                for (signal.planes) |plane| if (plane.len != self.frames) return error.InvalidDecodedBlock;
            },
        }
    }
};

test "decoded HOA and authored-object contracts do not guess from channel count" {
    const layout: formats.Layout = .five_one;
    const bed: Block = .{
        .sample_rate = 48000,
        .first_media_frame = 10,
        .frames = 1,
        .payload = .{ .pcm = .{ .layout = layout, .interleaved = &.{ 0, 0, 0, 0, 0, 0 } } },
    };
    try bed.validate(.{ .pcm = .five_one });
    try std.testing.expectError(error.MismatchedDecodedFormat, bed.validate(.{ .ambisonics = .{ .order = 1 } }));
    try std.testing.expectError(error.MismatchedDecodedFormat, bed.validate(.{ .objects = .{ .maximum_objects = 6 } }));
}
