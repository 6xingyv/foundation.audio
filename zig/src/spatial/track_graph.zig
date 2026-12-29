const std = @import("std");
const RenderTime = @import("head_pose.zig").RenderTime;
const graph = @import("../graph/graph.zig");
const formats = @import("../graph/format.zig");
const max_channels = formats.max_channels;
const decode = @import("../decode/block.zig");
const objects = @import("objects.zig");
const hrtf = @import("hrtf.zig");
const vbap = @import("vbap.zig");
const hrtf_hoa = @import("ambisonic_binaural.zig");
const room = @import("room_tail.zig");
const pose = @import("head_pose.zig");
const bed_router = @import("channel_bed.zig");
const output = @import("../output/sink.zig");

pub const Route = union(enum) {
    speakers: struct { layout: graph.Layout, calibration: []const vbap.Calibration = &.{} },
    /// Explicit, verified software-headphone route only. Bank and pose provider
    /// must outlive the track renderer. A separate graph instance per track
    /// ensures one media source can't borrow another source's convolution history.
    headphones: struct {
        bank: *const hrtf.Bank,
        room_strength: ?*const room.Strength = null,
        provider: ?*const pose.HeadPoseProvider = null,
        allow_builtin_derived_hrir: bool = true,
        drain_ordinary_effect: bool = false,
    },

    pub fn layout(self: Route) graph.Layout {
        return switch (self) {
            .speakers => |route| route.layout,
            .headphones => .stereo,
        };
    }
};

const Processing = union(enum) {
    pcm: output.Mapper,
    speakers: struct {
        renderer: vbap.Renderer,
        input: graph.SpeakerInput = undefined,
        bed_remap: ?output.Mapper = null,
    },
    binaural: graph.BinauralInput,
    hoa: graph.AmbisonicInput,
    hoa_binaural: struct { renderer: hrtf_hoa.Binaural, input: graph.AmbisonicBinauralInput = undefined },
};

pub const Track = struct {
    allocator: std.mem.Allocator,
    rate: u32,
    format: decode.Format,
    layout: graph.Layout,
    processing: Processing,
    bass_fold: ?bed_router.LfeFold = null,
    room_tail: ?room.Tail = null,
    plan: ?*graph.Plan = null,
    drain_ordinary_effect: bool = false,
    effect_tail: usize = 0,
    tail_end: usize = 0,
    tail_frame: u64 = 0,

    pub fn create(a: std.mem.Allocator, rate: u32, format: decode.Format, route: Route) !*Track {
        if (rate < 8000 or rate > 384000 or !route.layout().valid()) return error.InvalidTrackRoute;
        const self = try a.create(Track);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .rate = rate,
            .format = format,
            .layout = route.layout(),
            .drain_ordinary_effect = route == .headphones and route.headphones.drain_ordinary_effect,
            .processing = switch (route) {
                .speakers => |speaker| switch (format) {
                    .channel_bed, .pcm => |layout| .{ .pcm = try bed_router.matrix(a, layout, speaker.layout, speaker.calibration) },
                    .objects => .{ .speakers = .{ .renderer = try vbap.Renderer.init(a, speaker.layout, speaker.calibration) } },
                    .ambisonics => |signal| .{ .hoa = try graph.AmbisonicInput.init(signal.order, speaker.layout, speaker.calibration) },
                },
                .headphones => |headphone| switch (format) {
                    .channel_bed => |layout| .{ .binaural = try graph.BinauralInput.initDryBed(a, headphone.bank, rate, layout, headphone.provider) },
                    .pcm => |layout| .{ .binaural = try graph.BinauralInput.init(a, headphone.bank, rate, 0, layout, .mute, headphone.provider) },
                    .objects => |scene| .{ .binaural = try graph.BinauralInput.initWithBankPolicy(
                        a,
                        headphone.bank,
                        rate,
                        scene.maximum_objects,
                        scene.bed_layout,
                        .mute,
                        headphone.provider,
                        headphone.allow_builtin_derived_hrir,
                    ) },
                    .ambisonics => |signal| .{ .hoa_binaural = .{ .renderer = try hrtf_hoa.Binaural.init(a, signal.order, headphone.bank, rate, graph.block_frames) } },
                },
            },
        };
        errdefer self.destroyProcessing();
        const bed_layout: ?graph.Layout = switch (format) {
            .channel_bed => |layout| layout,
            .objects => |scene| scene.bed_layout,
            else => null,
        };
        if (bed_layout) |layout|
            self.bass_fold = try bed_router.LfeFold.init(layout, self.layout, rate);
        if (route == .headphones and format != .channel_bed) {
            if (route.headphones.room_strength) |strength|
                self.room_tail = try room.Tail.initMode(a, rate, strength, format == .objects and
                    route.headphones.allow_builtin_derived_hrir and route.headphones.bank.model == .measured_grid);
        }
        const node = switch (self.processing) {
            .pcm => return self,
            .speakers => |*speaker| node: {
                speaker.input = graph.SpeakerInput.init(&speaker.renderer, format.objects.bed_layout) catch |err| switch (err) {
                    error.UnsupportedBedLayout => mapped: {
                        // Keep object planes separate. Only the accompanying
                        // speaker bed is folded by the explicit stereo/mono
                        // compatibility policy; no synthesized LFE/object.
                        const bed = format.objects.bed_layout orelse return err;
                        speaker.bed_remap = try bed_router.matrix(a, bed, self.layout, route.speakers.calibration);
                        break :mapped try graph.SpeakerInput.init(&speaker.renderer, self.layout);
                    },
                    else => return err,
                };
                break :node graph.Node.bindSpeakerInput(&speaker.input, 0);
            },
            .binaural => |*renderer| graph.Node.bindBinauralInput(renderer, 0),
            .hoa => |*input| graph.Node.bindAmbisonicInput(input, 0),
            .hoa_binaural => |*headphone| node: {
                headphone.input = .{ .renderer = &headphone.renderer, .pose_provider = route.headphones.provider };
                break :node graph.Node.bindAmbisonicBinauralInput(&headphone.input, 0);
            },
        };
        self.plan = try graph.compile(a, .{ .sample_rate = rate, .layout = self.layout }, &.{node}, &.{.{ .node = 0 }});
        return self;
    }

    pub fn destroy(self: *Track) void {
        if (self.plan) |plan| plan.destroy();
        self.destroyProcessing();
        self.allocator.destroy(self);
    }

    fn destroyProcessing(self: *Track) void {
        if (self.room_tail) |*tail| tail.deinit(self.allocator);
        switch (self.processing) {
            .speakers => |*value| value.renderer.deinit(self.allocator),
            .binaural => |*value| value.deinit(self.allocator),
            .hoa_binaural => |*value| value.renderer.deinit(self.allocator),
            else => {},
        }
    }

    /// The final sink guards folds/overlap, not a discrete speaker copy.
    pub fn needsPeakGuard(self: *const Track) bool {
        return self.bass_fold != null or switch (self.processing) {
            .pcm => |*mapper| bed_router.sums(mapper),
            else => true,
        };
    }

    fn addBass(self: *Track, block: decode.Block, offset: usize, frames: usize, out: []f32) void {
        if (self.bass_fold) |*bus| {
            const bed: ?decode.Pcm = switch (block.payload) {
                .pcm => |pcm| pcm,
                .objects => |scene| if (scene.bed) |b| .{ .layout = b.layout, .interleaved = b.interleaved } else null,
                else => null,
            };
            const channels = if (bed) |b| b.layout.channels() else 0;
            bus.add(if (bed) |b| b.interleaved[offset * channels ..][0 .. frames * channels] else null, channels, out, self.layout.channels());
        }
    }

    /// Bounded extra presentation time for authored scenes. Ordinary PCM
    /// does not schedule an EOF extension by default: dry channel beds have no synthetic
    /// room/rear cues, but direct HRIR and the 120 Hz LFE fold (when enabled)
    /// still have filter history. That history is not a room/effect tail and
    /// is intentionally not appended to PCM EOF (including when there is
    /// no successor) or to gapless media boundaries. Program DSP may opt in
    /// to the same bounded drain strictly into otherwise empty output.
    pub fn tailFrames(self: *const Track) usize {
        return self.effect_tail;
    }

    pub fn renderTail(self: *Track, graph_first_frame: u64, presentation: ?u64, destination: []f32) usize {
        return self.renderTailAt(graph_first_frame, RenderTime.fromPrediction(presentation), destination);
    }

    pub fn renderTailAt(self: *Track, graph_first_frame: u64, presentation: RenderTime, destination: []f32) usize {
        @memset(destination, 0);
        const n = @min(self.effect_tail, graph.block_frames, destination.len / self.layout.channels());
        if (n == 0) return 0;
        const dst = destination[0 .. n * self.layout.channels()];
        const first = self.tail_frame;
        switch (self.processing) {
            .binaural => |*renderer| self.plan.?.pullSignalsWithTime(
                graph_first_frame,
                n,
                &.{.{ .binaural = .{
                    .renderer = renderer,
                    .block = .{ .first_frame = first, .frames = n, .planes = &.{} },
                } }},
                &.{dst},
                presentation,
            ),
            .hoa_binaural => |*hoa| {
                const zeros: [graph.block_frames]f32 = @splat(0);
                const planes: [4][]const f32 = @splat(zeros[0..n]);
                const count: usize = if (hoa.renderer.order == 0) 1 else 4;
                self.plan.?.pullSignalsWithTime(graph_first_frame, n, &.{.{ .ambisonic_binaural = .{
                    .input = &hoa.input,
                    .first_frame = first,
                    .planes = planes[0..count],
                } }}, &.{dst}, presentation);
            },
            else => return 0,
        }
        if (self.room_tail) |*tail| tail.process(dst, first, false);
        if (self.bass_fold) |*bus| bus.add(null, 0, dst, self.layout.channels());

        // Explicit finite policy for feedback and DC filters; retain all
        // scheduled early arrivals before beginning the final half-cosine.
        if (self.tail_end != 0) {
            for (0..n) |i| {
                const remaining = self.effect_tail - i - 1;
                if (remaining >= self.tail_end) continue;
                const t = @as(f32, @floatFromInt(remaining)) / @as(f32, @floatFromInt(self.tail_end));
                const gain = 0.5 - 0.5 * @cos(std.math.pi * t);
                for (dst[i * self.layout.channels() ..][0..self.layout.channels()]) |*sample| sample.* *= gain;
            }
        }
        self.tail_frame = first +| n;
        self.effect_tail -= n;
        if (self.effect_tail == 0) self.reset();
        return n;
    }

    pub fn reset(self: *Track) void {
        self.effect_tail = 0;
        self.tail_end = 0;
        self.tail_frame = 0;
        if (self.bass_fold) |*bus| bus.reset();
        if (self.room_tail) |*tail| tail.reset();
        if (self.plan) |plan| plan.resetDelays();
    }

    /// Called on already validated owned/leased storage. Offset/range are
    /// physical samples at the current processing rate, never a byte count.
    /// A destination timestamp may be absent (fixed head); the decoded
    /// absolute media position is retained independently at every slice.
    pub fn render(
        self: *Track,
        block: decode.Block,
        offset: usize,
        frames: usize,
        graph_first_frame: u64,
        first_presentation_ns: ?u64,
        destination: []f32,
    ) !void {
        return self.renderAt(block, offset, frames, graph_first_frame, RenderTime.fromPrediction(first_presentation_ns), destination);
    }

    pub fn renderAt(
        self: *Track,
        block: decode.Block,
        offset: usize,
        frames: usize,
        graph_first_frame: u64,
        time: RenderTime,
        destination: []f32,
    ) !void {
        if (block.sample_rate != self.rate) return error.TrackSampleRateMismatch;
        if (offset > block.frames or frames > block.frames - offset or frames > graph.block_frames or
            destination.len != frames * self.layout.channels()) return error.InvalidTrackSlice;
        if (offset == 0 and block.discontinuity) self.reset();
        const first = block.first_media_frame + offset;
        var planes: [64]objects.Plane = undefined;
        var coefficients: [@import("ambisonics.zig").max_coefficients][]const f32 = undefined;
        var bed_pcm: [graph.block_frames * max_channels]f32 = undefined;
        const source: graph.GraphSource = switch (self.processing) {
            .pcm => |*mapper| {
                if (block.payload != .pcm) return error.InvalidTrackSlice;
                const pcm = block.payload.pcm;
                const channels = mapper.source_channels;
                mapper.apply(pcm.interleaved[offset * channels ..][0 .. frames * channels], destination);
                self.addBass(block, offset, frames, destination);
                return;
            },
            .speakers => |*speaker| rendered: {
                var object_block = try objectSlice(block, offset, frames, &planes);
                if (speaker.bed_remap) |*remap| {
                    if (object_block.bed) |bed| {
                        const interleaved = bed_pcm[0 .. frames * remap.destination_channels];
                        remap.apply(bed.interleaved, interleaved);
                        object_block.bed = .{ .layout = self.layout, .interleaved = interleaved };
                    }
                }
                break :rendered .{ .objects = .{ .input = &speaker.input, .block = object_block } };
            },
            .binaural => |*renderer| .{ .binaural = .{
                .renderer = renderer,
                .block = if (block.payload == .pcm) pcm_as_bed: {
                    const pcm = block.payload.pcm;
                    const channels = pcm.layout.channels();
                    break :pcm_as_bed .{
                        .first_frame = first,
                        .frames = frames,
                        .bed = .{ .layout = pcm.layout, .interleaved = pcm.interleaved[offset * channels ..][0 .. frames * channels] },
                        .planes = &.{},
                    };
                } else try objectSlice(block, offset, frames, &planes),
            } },
            .hoa => |*hoa| .{ .ambisonics = .{ .input = hoa, .planes = try coefficientSlice(block, offset, frames, &coefficients) } },
            .hoa_binaural => |*hoa| .{ .ambisonic_binaural = .{
                .input = &hoa.input,
                .first_frame = first,
                .planes = try coefficientSlice(block, offset, frames, &coefficients),
            } },
        };
        self.plan.?.pullSignalsWithTime(graph_first_frame, frames, &.{source}, &.{destination}, time);
        if (self.room_tail) |*tail| tail.process(destination, first, false);
        self.addBass(block, offset, frames, destination);
        if (frames == 0 or self.format == .channel_bed or (self.format == .pcm and !self.drain_ordinary_effect)) return;
        const physical = switch (self.processing) {
            .binaural => |*r| r.effectTailFrames(),
            .hoa_binaural => |*h| h.renderer.effectTailFrames(),
            else => return,
        };
        self.tail_frame = first + frames;
        // The room's longest LF RT60 is 340 ms. 400 ms is an output policy,
        // not a claim that an IIR reaches mathematical zero; fade its final 25 ms.
        self.tail_end = if (self.room_tail != null or self.bass_fold != null) self.rate / 40 else 0;
        const room_frames = if (self.room_tail) |*tail| if (tail.age != 0) self.rate * 2 / 5 else 0 else 0;
        self.effect_tail = physical + @max(room_frames, self.tail_end);
        // Avoid overflowing absolute DSP time if a caller gives an extreme timestamp.
        self.effect_tail = @intCast(@min(@as(u64, self.effect_tail), std.math.maxInt(u64) - self.tail_frame));
    }

    fn objectSlice(block: decode.Block, offset: usize, frames: usize, planes: []objects.Plane) !objects.Block {
        if (block.payload != .objects) return error.InvalidTrackSlice;
        const scene = block.payload.objects;
        if (scene.planes.len > planes.len) return error.TooManyObjects;
        for (scene.planes, planes[0..scene.planes.len]) |plane, *result| {
            result.* = .{ .id = plane.id, .samples = plane.samples[offset..][0..frames], .keys = plane.keys };
        }
        var bed = scene.bed;
        if (bed) |*value| {
            const n = value.layout.channels();
            value.interleaved = value.interleaved[offset * n ..][0 .. frames * n];
        }
        return .{ .first_frame = block.first_media_frame + offset, .frames = frames, .planes = planes[0..scene.planes.len], .bed = bed };
    }

    fn coefficientSlice(block: decode.Block, offset: usize, frames: usize, result: [][]const f32) ![]const []const f32 {
        if (block.payload != .ambisonics or block.payload.ambisonics.planes.len > result.len)
            return error.InvalidTrackSlice;
        const planes = block.payload.ambisonics.planes;
        for (planes, result[0..planes.len]) |input, *out| out.* = input[offset..][0..frames];
        return result[0..planes.len];
    }
};

test "typed tracks split a decoded block without rebasing object media metadata" {
    const a = std.testing.allocator;
    const format: decode.Format = .{ .objects = .{ .maximum_objects = 1 } };
    const track = try Track.create(a, 48000, format, .{ .speakers = .{ .layout = .stereo } });
    defer track.destroy();
    const keyframes: []const objects.Keyframe = &.{
        .{ .frame = 100, .position = .{ 1, 0.5, 0 }, .gain = 0.25 },
        .{ .frame = 103, .position = .{ 1, -0.5, 0 }, .gain = 0.75 },
    };
    const decoded: decode.Block = .{
        .sample_rate = 48000,
        .first_media_frame = 100,
        .frames = 4,
        .discontinuity = true,
        .payload = .{ .objects = .{
            .first_frame = 100,
            .frames = 4,
            .planes = &.{.{ .id = 11, .samples = &.{ 1, 1, 1, 1 }, .keys = keyframes }},
        } },
    };
    try decoded.validate(format);
    var left: [4]f32 = undefined;
    var right: [4]f32 = undefined;
    try track.render(decoded, 0, 2, 1, null, &left);
    try track.render(decoded, 2, 2, 3, null, &right);
    var whole: [8]f32 = undefined;
    try track.render(decoded, 0, 4, 1, null, &whole);
    try std.testing.expectEqualSlices(f32, &left, whole[0..4]);
    try std.testing.expectEqualSlices(f32, &right, whole[4..8]);
}

test "JOC-shaped bed folds LFE independently of actual authored object planes" {
    const a = std.testing.allocator;
    const lfe: graph.Layout = .{ .custom = try graph.SpeakerLayout.init(&.{.lfe}) };
    const format: decode.Format = .{ .objects = .{ .maximum_objects = 1, .bed_layout = lfe } };
    const track = try Track.create(a, 48000, format, .{ .speakers = .{ .layout = .stereo } });
    defer track.destroy();
    const block: decode.Block = .{
        .sample_rate = 48000,
        .first_media_frame = 0,
        .frames = 1,
        .payload = .{ .objects = .{
            .first_frame = 0,
            .frames = 1,
            .bed = .{ .layout = lfe, .interleaved = &.{0.25} },
            .planes = &.{.{ .id = 1, .samples = &.{1}, .keys = &.{.{ .frame = 0, .position = .{ 1, 0, 0 } }} }},
        } },
    };
    try block.validate(format);
    var stereo: [2]f32 = undefined;
    try track.render(block, 0, 1, 0, null, &stereo);
    // Closed-form first sample of an initially empty 120 Hz Butterworth
    // low-pass, with -6 dB bus trim then equal-power split to two speakers.
    const k: f64 = @tan(@as(f64, std.math.pi) * 120 / 48000);
    const lfe_onset = (0.25 * 0.5 / @sqrt(2.0)) * k * k / (1 + @sqrt(2.0) * k + k * k);
    const expected: f32 = @floatCast(1.0 / @sqrt(@as(f64, 2)) + lfe_onset);
    for (stereo) |sample| try std.testing.expectApproxEqAbs(expected, sample, 0.0000001);
}

test "shuffled and height-extended six-channel beds keep physical side geometry" {
    const six: formats.Layout = .{ .custom = try formats.SpeakerLayout.init(&.{
        .side_right, .lfe, .front_left, .front_right, .side_left, .front_center,
    }) };
    const height: formats.Layout = .{ .custom = try formats.SpeakerLayout.init(&.{
        .top_front_right, .side_right, .lfe2, .front_left, .top_front_left, .front_right, .side_left, .front_center,
    }) };
    for ([_]formats.Layout{ .five_one, six, height }) |layout| {
        const l = vbap.nominalIn(&layout, .side_left) orelse return error.MissingSide;
        const r = vbap.nominalIn(&layout, .side_right) orelse return error.MissingSide;
        try std.testing.expectApproxEqAbs(@as(f32, -0.34202014), l[0], 0.00001);
        try std.testing.expectApproxEqAbs(@as(f32, 0.93969262), l[1], 0.00001);
        try std.testing.expectApproxEqAbs(l[0], r[0], 0.00001);
        try std.testing.expectApproxEqAbs(-l[1], r[1], 0.00001);
        try std.testing.expectEqual(@as(f32, 0), l[2]);
    }
    const wide: formats.Layout = .seven_one;
    const side = vbap.nominalIn(&wide, .side_left) orelse return error.MissingSide;
    const rear = vbap.nominalIn(&wide, .back_left) orelse return error.MissingRear;
    try std.testing.expectApproxEqAbs(@as(f32, 0), side[0], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), side[1], 0.00001);
    // This engine places discrete back surrounds at +/-145 degrees.
    try std.testing.expectApproxEqAbs(@as(f32, -0.81915204), rear[0], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.57357645), rear[1], 0.00001);
}

test "channel-bed LFE is discrete when available and otherwise folds once through 120 Hz" {
    const a = std.testing.allocator;
    const layout: formats.Layout = .{ .custom = try formats.SpeakerLayout.init(&.{ .lfe, .front_left, .front_right }) };
    const reordered: formats.Layout = .{ .custom = try formats.SpeakerLayout.init(&.{ .front_left, .lfe, .front_right }) };
    const direct = try Track.create(a, 48000, .{ .channel_bed = layout }, .{ .speakers = .{ .layout = reordered } });
    defer direct.destroy();
    const folded = try Track.create(a, 48000, .{ .channel_bed = layout }, .{ .speakers = .{ .layout = .stereo } });
    defer folded.destroy();
    const frames = 128;
    var source: [frames * 3]f32 = @splat(0);
    var discrete: [frames * 3]f32 = undefined;
    var stereo: [frames * 2]f32 = undefined;
    for ([_]bool{ false, true }) |alternating| {
        folded.reset();
        for (0..frames) |i| source[3 * i] = if (alternating and i % 2 == 1) -0.25 else 0.25;
        for (0..20) |block| {
            const packet: decode.Block = .{
                .sample_rate = 48000,
                .first_media_frame = block * frames,
                .frames = frames,
                .payload = .{ .pcm = .{ .interleaved = &source, .layout = layout } },
            };
            try direct.render(packet, 0, frames, block * frames, null, &discrete);
            try folded.render(packet, 0, frames, block * frames, null, &stereo);
        }
        const dc: f32 = 0.125 / @sqrt(@as(f32, 2));
        for (0..frames) |i| {
            try std.testing.expectEqual([3]f32{ 0, source[3 * i], 0 }, discrete[3 * i ..][0..3].*);
            try std.testing.expectEqual(stereo[2 * i], stereo[2 * i + 1]);
            if (alternating)
                try std.testing.expect(@abs(stereo[2 * i]) < 0.0005)
            else
                try std.testing.expectApproxEqAbs(dc, stereo[2 * i], 0.0001);
        }
    }
}
