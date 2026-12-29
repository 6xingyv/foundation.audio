const std = @import("std");
const graph = @import("../graph/graph.zig");
const Mapper = @import("sink.zig").Mapper;
const channel_bed = @import("../spatial/channel_bed.zig");
const LfeFold = channel_bed.LfeFold;
const PeakGuard = @import("../spatial/peak_guard.zig").PeakGuard;

// Device-layout mapping, exactly one dry LFE fold and linked peak safety live
// in a prepared graph. The callback borrows an optional transport envelope;
// device routing still owns the format snapshot and the output buffer.
pub const Stage = struct {
    allocator: std.mem.Allocator,
    mapping: Mapper,
    matrix_can_sum: bool,
    fold: ?LfeFold,
    peak: PeakGuard,
    plan: *graph.Plan = undefined,
    input: graph.External = .{ .port = 0 },
    gains: ?[]const f32 = null,
    guarding: bool = false,

    pub fn create(a: std.mem.Allocator, map: Mapper, rate: u32) !*Stage {
        const self = try a.create(Stage);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .mapping = map,
            .matrix_can_sum = channel_bed.sums(&map),
            .fold = try LfeFold.init(map.source, map.destination, rate),
            .peak = PeakGuard.init(rate),
        };
        var source = graph.Node.bind(&self.input, &.{}, 1);
        source.output_layouts = (&self.mapping.source)[0..1];
        var output = graph.Node.bindPcm(self, &.{.{ .node = 0 }}, 1);
        output.input_layouts = (&self.mapping.source)[0..1];
        output.output_layouts = (&self.mapping.destination)[0..1];
        self.plan = try graph.compile(a, .{ .sample_rate = rate, .layout = self.mapping.destination }, &.{ source, output }, &.{.{ .node = 1 }});
        return self;
    }

    pub fn destroy(self: *Stage) void {
        self.plan.destroy();
        self.allocator.destroy(self);
    }

    pub fn reset(self: *Stage) void {
        if (self.fold) |*fold| fold.reset();
        self.peak.reset();
        self.guarding = false;
        self.plan.resetDelays();
    }

    pub fn render(self: *Stage, first: u64, audio: []const f32, output: []f32, gains: ?[]const f32, guard: bool) void {
        const frames = output.len / self.mapping.destination_channels;
        std.debug.assert(frames <= graph.block_frames and audio.len == frames * self.mapping.source_channels);
        if (gains) |envelope| std.debug.assert(envelope.len == frames);
        // Routing a coherent full-scale bed into fewer speakers can peak
        // even without an engine envelope. Compute this once during setup.
        const enabled = guard or self.matrix_can_sum or self.fold != null;
        if (self.guarding != enabled) self.peak.reset();
        self.guarding = enabled;
        if (self.mapping.identity and gains == null and !enabled) {
            if (audio.ptr != output.ptr) @memcpy(output, audio);
            return;
        }
        self.gains = gains;
        defer self.gains = null;
        self.plan.pullPcm(first, frames, &.{audio}, &.{output});
    }

    pub fn process(self: *Stage, block: graph.PcmBlock) void {
        const audio = block.inputs[0];
        const output = block.outputs[0];
        const channels = self.mapping.destination_channels;
        self.mapping.apply(audio, output);
        if (self.fold) |*fold| fold.add(audio, self.mapping.source_channels, output, channels);
        if (self.gains) |gains| for (gains, 0..) |gain, i| {
            for (output[i * channels ..][0..channels]) |*sample| sample.* *= gain;
        };
        if (self.guarding) self.peak.processPcm(output, channels);
    }
};
