const std = @import("std");
const graph = @import("../graph/graph.zig");
const formats = @import("../graph/format.zig");
const dsp = @import("dsp.zig");
const Ring = @import("../ring.zig").Ring;

pub const maximum_samples = 2 * formats.max_channels;
/// Lead and incoming bed in the same ordered playback layout.
pub const Frame = [maximum_samples]f32;

pub const Program = struct {
    layout: graph.Layout,
    channels: usize,
    stereo_fronts: ?[2]usize,
    pcm: Ring(Frame),
    outgoing: graph.External = .{ .port = 0 },
    incoming: graph.External = .{ .port = 1 },
    mix: graph.External = .{ .port = 2 },
    flags: graph.External = .{ .port = 3 },
    mixer: Mixer = .{},
    plan: *graph.Plan = undefined,

    pub fn create(allocator: std.mem.Allocator, rate: u32, layout: graph.Layout, capacity: usize) !*Program {
        if (!layout.valid()) return error.InvalidOutputLayout;
        const self = try allocator.create(Program);
        errdefer allocator.destroy(self);
        self.* = .{
            .layout = layout,
            .channels = layout.channels(),
            .stereo_fronts = if (std.mem.indexOfScalar(formats.Speaker, layout.speakers(), .front_left)) |left|
                (if (std.mem.indexOfScalar(formats.Speaker, layout.speakers(), .front_right)) |right| .{ left, right } else null)
            else
                null,
            .pcm = try Ring(Frame).init(allocator, capacity),
        };
        errdefer self.pcm.deinit(allocator);
        var lead = graph.Node.bind(&self.outgoing, &.{}, 1);
        var follow = graph.Node.bind(&self.incoming, &.{}, 1);
        lead.output_layouts = &.{layout};
        follow.output_layouts = &.{layout};
        var control = graph.Node.bind(&self.mix, &.{}, 1);
        control.output_signals = &.{.control};
        var flags = graph.Node.bind(&self.flags, &.{}, 1);
        flags.output_signals = &.{.control};
        var mix = graph.Node.bindPcm(&self.mixer, &.{ .{ .node = 0 }, .{ .node = 1 }, .{ .node = 2 }, .{ .node = 3 } }, 1);
        mix.input_signals = &.{ .pcm, .pcm, .control, .control };
        mix.input_layouts = &.{ layout, layout, .stereo, .stereo };
        mix.output_layouts = &.{layout};
        self.plan = try graph.compile(allocator, .{ .sample_rate = rate, .layout = layout }, &.{ lead, follow, control, flags, mix }, &.{.{ .node = 4 }});
        return self;
    }

    pub fn destroy(self: *Program, allocator: std.mem.Allocator) void {
        self.plan.destroy();
        self.pcm.deinit(allocator);
        allocator.destroy(self);
    }
};

const Mixer = struct {
    pub fn process(_: *Mixer, block: graph.PcmBlock) void {
        const channels = block.output_layouts[0].channels();
        for (0..block.frames) |frame| {
            const offset = frame * channels;
            const lead = block.inputs[0][offset..][0..channels];
            const follow = block.inputs[1][offset..][0..channels];
            const output = block.outputs[0][offset..][0..channels];
            const progress = block.inputs[2][2 * frame];
            const gain = block.inputs[2][2 * frame + 1];
            if (progress < 0) {
                for (output, lead) |*sample, value| sample.* = value * gain;
            } else if (block.inputs[3][2 * frame + 1] != 0) {
                const t = dsp.smoothProgress(progress);
                for (output, lead, follow) |*sample, a, b| sample.* = (a * (1 - t) + b * t) * gain;
            } else {
                for (output, lead, follow) |*sample, a, b| {
                    sample.* = dsp.crossfade(a, b, progress) * gain;
                }
            }
        }
    }
};
