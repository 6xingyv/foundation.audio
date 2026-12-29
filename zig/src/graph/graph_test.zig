const std = @import("std");
const g = @import("graph.zig");
const stereo = g.Stereo;
const a = std.testing.allocator;

const Split = struct {
    pub fn process(_: *Split, b: g.Block) void {
        @memcpy(b.outputs[0], b.inputs[0]);
        for (b.inputs[0], b.outputs[1]) |sample, *out| out.* = .{ sample[0] * 2, sample[1] * 2 };
    }
};
const Delay = struct {
    previous: stereo = .{ 0, 0 },
    pub fn process(self: *Delay, b: g.Block) void {
        for (b.inputs[0], b.outputs[0]) |sample, *out| {
            out.* = self.previous;
            self.previous = sample;
        }
    }
};
const Sum = struct {
    pub fn process(_: *Sum, b: g.Block) void {
        for (b.inputs[0], b.inputs[1], b.outputs[0]) |left, right, *out| {
            out.* = .{ left[0] + right[0], left[1] + right[1] };
        }
    }
};

test "a DAG aligns edges at a join and independent outputs at the sink" {
    var source: g.External = .{ .port = 0 };
    var split: Split = .{};
    var delay: Delay = .{};
    var sum: Sum = .{};
    // The declaration order is deliberately different from execution order.
    var nodes = [_]g.Node{
        g.Node.bind(&sum, &.{ .{ .node = 2 }, .{ .node = 1, .index = 1 } }, 1),
        g.Node.bind(&split, &.{.{ .node = 3 }}, 2),
        g.Node.bind(&delay, &.{.{ .node = 1 }}, 1),
        g.Node.bind(&source, &.{}, 1),
    };
    nodes[2].latency = 1;
    const plan = try g.compile(a, .{ .sample_rate = 48000 }, &nodes, &.{ .{ .node = 0 }, .{ .node = 3 } });
    defer plan.destroy();
    const input = [_]stereo{ .{ 1, -1 }, .{ 2, -2 }, .{ 3, -3 } };
    var mixed: [3]stereo = undefined;
    var dry: [3]stereo = undefined;
    plan.pull(0, 1, &.{input[0..1]}, &.{ mixed[0..1], dry[0..1] });
    plan.pull(1, 2, &.{input[1..]}, &.{ mixed[1..], dry[1..] });
    try std.testing.expectEqual(@as(usize, 1), plan.latency);
    try std.testing.expectEqualSlices(stereo, &.{ .{ 0, 0 }, .{ 3, -3 }, .{ 6, -6 } }, &mixed);
    try std.testing.expectEqualSlices(stereo, &.{ .{ 0, 0 }, .{ 1, -1 }, .{ 2, -2 } }, &dry);
}

test "a live swap is visible at a block boundary and bypass removes intrinsic delay" {
    var source: g.External = .{ .port = 0 };
    var delay: Delay = .{};
    var nodes = [_]g.Node{
        g.Node.bind(&source, &.{}, 1),
        g.Node.bind(&delay, &.{.{ .node = 0 }}, 1),
    };
    nodes[1].latency = 1;
    var live: g.Live = .{ .current = try g.compile(a, .{ .sample_rate = 48000 }, &nodes, &.{.{ .node = 1 }}) };
    defer live.deinit();
    const input = [_]stereo{.{ 7, 4 }};
    var output: [1]stereo = undefined;
    live.current.pull(0, 1, &.{&input}, &.{&output});
    try std.testing.expectEqual(stereo{ 0, 0 }, output[0]);

    nodes[1].bypass = true;
    live.publish(try g.compile(a, .{ .sample_rate = 48000 }, &nodes, &.{.{ .node = 1 }}));
    try std.testing.expectEqual(@as(usize, 1), live.current.latency);
    const next = live.atBlockBoundary();
    try std.testing.expectEqual(@as(usize, 0), next.latency);
    next.pull(1, 1, &.{&input}, &.{&output});
    try std.testing.expectEqual(input[0], output[0]);
    live.collect();
}

test "the compiler rejects cycles and reuses dead signal buffers" {
    var source: g.External = .{ .port = 0 };
    var delay: Delay = .{};
    const cyclic = [_]g.Node{
        g.Node.bind(&delay, &.{.{ .node = 1 }}, 1),
        g.Node.bind(&delay, &.{.{ .node = 0 }}, 1),
    };
    try std.testing.expectError(error.Cycle, g.compile(a, .{ .sample_rate = 48000 }, &cyclic, &.{.{ .node = 0 }}));
    var nodes = [_]g.Node{
        g.Node.bind(&source, &.{}, 1),
        g.Node.bind(&delay, &.{.{ .node = 0 }}, 1),
        g.Node.bind(&delay, &.{.{ .node = 1 }}, 1),
    };
    nodes[1].bypass = true;
    nodes[2].bypass = true;
    const plan = try g.compile(a, .{ .sample_rate = 48000 }, &nodes, &.{.{ .node = 2 }});
    defer plan.destroy();
    try std.testing.expectEqual(@as(usize, 2 * g.block_frames), plan.buffers.len);
}

const MonoKernel = struct {
    seen: usize = 0,
    pub fn process(self: *MonoKernel, b: g.PcmBlock) void {
        std.debug.assert(b.sample_rate == 24000 and b.frames == 32 and b.inputs[0].len == b.frames);
        std.debug.assert(b.input_layouts[0] == .mono and b.output_layouts[0] == .mono);
        self.seen += b.frames;
        @memcpy(b.outputs[0], b.inputs[0]);
    }
};

test "sink negotiation inserts rate, layout and fixed block adapters only at conflicts" {
    var source: g.External = .{ .port = 0 };
    var kernel: MonoKernel = .{};
    var processor = g.Node.bindPcm(&kernel, &.{.{ .node = 0 }}, 1);
    processor.sample_rate = 24000;
    processor.quantum = 32;
    processor.input_layouts = &.{.mono};
    processor.output_layouts = &.{.mono};
    const nodes = [_]g.Node{ g.Node.bind(&source, &.{}, 1), processor };
    const plan = try g.compile(a, .{ .sample_rate = 48000 }, &nodes, &.{.{ .node = 1 }});
    defer plan.destroy();
    const pcm: [g.block_frames]stereo = @splat(.{ 0.75, 0.25 });
    var result: [g.block_frames]stereo = undefined;
    var position: u64 = 0;
    for (0..20) |_| {
        // Use a non-multiple of the device quantum to exercise rational phase.
        plan.pull(position, 97, &.{&pcm}, &.{&result});
        position += 97;
    }
    try std.testing.expectEqual(@as(usize, 960), kernel.seen);
    try std.testing.expect(plan.latency > 64);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), result[96][0], 0.0001);
    try std.testing.expectEqual(result[96][0], result[96][1]);
}

test "AutoMix keeps the original pitch even when both tracks report different keys" {
    const automix = @import("../transition/automix.zig");
    const plan = automix.Schedule.plan(48000, 480000, 192000, .{ .bpm = 100, .key = 2 }, .{ .bpm = 104, .key = 0 });
    try std.testing.expectEqual(@as(u64, 0), plan.start % 28800);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0 / 104.0), plan.incomingSpeed(plan.start), 0.0001);
    try std.testing.expectEqual(@as(f32, 1), plan.pitch.at(plan.start));
    try std.testing.expectEqual(@as(f32, 1), plan.pitch.at(plan.end - 100));
    try std.testing.expectEqual(@as(f32, 1), plan.incomingSpeed(plan.tempo_release.end));
    try std.testing.expectEqual(@as(f32, 1), plan.pitch.at(plan.end));
    const sample = plan.start + (plan.tempo.end - plan.start) / 2;
    try std.testing.expect(plan.outgoingSpeed(sample) > 1);
    try std.testing.expectApproxEqAbs(plan.outgoingSpeed(sample) * 100, plan.incomingSpeed(sample) * 104, 0.0001);
    const ramp: @import("automation.zig").Automation = .{ .start = 9, .end = 11, .from = 0, .to = 1 };
    try std.testing.expectEqual(@as(f32, 0.5), ramp.at(10));
}

test "AutoMix leaves incompatible tempos and same-track loops at native speed" {
    const automix = @import("../transition/automix.zig");
    for ([_]f32{ 120, 150 }) |bpm| {
        const plan = automix.Schedule.plan(48000, 480000, 192000, .{ .bpm = 120 }, .{ .bpm = bpm, .cue_ms = 0 });
        try std.testing.expectEqual(@as(u64, 0), plan.incoming_offset);
        try std.testing.expectEqual(@as(f32, 1), plan.outgoingSpeed(plan.end));
        try std.testing.expectEqual(@as(f32, 1), plan.incomingSpeed(plan.start));
    }
}

test "accompaniment shares a tempo correction and converges before handoff" {
    const timing = @import("../transition/automix.zig").accompanimentTiming;
    const at_first_beat = timing(10800, 96000, 48000, 0.25);
    const at_second_beat = timing(10800, 96000, 48000, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, -20), at_first_beat[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 40), at_second_beat[1], 1e-5);
    try std.testing.expect(timing(9200, 96000, 48000, 0.25)[1] < 0);
    try std.testing.expectEqual([2]f32{ 0, 0 }, timing(10800, 96000, 48000, 1));
    try std.testing.expectEqual([2]f32{ 0, 0 }, timing(11000, 96000, 48000, 0.25));
}

test "a singing handoff can keep a full instrumental intro and automate the voices near its end" {
    const automix = @import("../transition/automix.zig");
    const rate = 48000;
    const plan = automix.Schedule.handoff(rate, 100 * rate, 81140, 96320, 0).?;
    try std.testing.expectEqual(@as(u64, 728640), plan.end - plan.start);
    const vocal = automix.VocalWindow.read(.{ 0, -1, -9790, 81140, 0, -1, 9868, 0, 96320, 0 }).?;
    try std.testing.expectEqual(@as(f32, 0), vocal.at(0.97));
    try std.testing.expectEqual(@as(f32, 1), vocal.at(0.99));
    try std.testing.expect(vocal.at(0.983) > 0 and vocal.at(0.983) < 1);
}

test "the two accompaniments overlap on both sides of the vocal handoff" {
    const vocal: @import("../transition/automix.zig").VocalWindow = .{ .start = 0.72, .end = 0.76 };
    try std.testing.expectEqual(@as(f32, 0), vocal.at(0.5));
    try std.testing.expect(vocal.bedAt(0.5) > 0.25);
    try std.testing.expectEqual(@as(f32, 1), vocal.at(0.76));
    try std.testing.expectApproxEqAbs(@as(f32, 0.55), vocal.bedAt(0.76), 0.00001);
    try std.testing.expect(vocal.bedAt(0.80) < 0.65);
    try std.testing.expectEqual(@as(f32, 1), vocal.bedAt(1));
}

test "the final mixer renders the new vocal over both accompaniments" {
    const mixer = @import("../nodes/transition.zig");
    const settings: std.atomic.Value(u32) = .init(0);
    var renderer: mixer.SeparatedMixer = .{ .settings = &settings, .separation = @splat(1) };
    var output: [2]stereo = undefined;
    var incoming_voice = [2]stereo{ .{ 0.8, 0 }, .{ 0.8, 0 } };
    var available = [2]stereo{ .{ 1, 0 }, .{ 1, 0 } };
    var controls = [2]stereo{ .{ 0.5, 0.33 }, .{ 0.76, 0.55 } };
    var flags = [2]stereo{ .{ 0, 2 }, .{ 0, 3 } };
    const block: g.Block = .{
        .format = .{ .sample_rate = 48000 },
        .first_frame = 0,
        .frames = 2,
        .inputs = &.{
            &.{ .{ 0.4, 0 }, .{ 0.4, 0 } }, // A voice
            &.{ .{ 0, 0.2 }, .{ 0, 0.2 } }, // A drums
            &.{ .{ 0, 0.3 }, .{ 0, 0.3 } }, // A bass
            &.{ .{ 0, 0.3 }, .{ 0, 0.3 } }, // A melody
            &.{ .{ 0.4, 0.8 }, .{ 0.4, 0.8 } },
            &available,
            &incoming_voice,
            &.{ .{ 0, 0.2 }, .{ 0, 0.2 } }, // B drums
            &.{ .{ 0, 0 }, .{ 0, 0 } },
            &.{ .{ 0, 0 }, .{ 0, 0 } },
            &.{ .{ 0.8, 0.2 }, .{ 0.8, 0.2 } },
            &.{ .{ 1, 0 }, .{ 1, 0 } },
            &controls,
            &flags,
            &.{ .{ 0, 0 }, .{ 0, 0 } },
        },
        .outputs = &.{&output},
        .external = &.{ &.{}, &.{}, &.{}, &.{}, &.{}, &.{ .{ 1, 0 }, .{ 1, 0 } } },
    };
    renderer.process(block);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4 * 0.91), output[0][0], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, (0.8 * 0.67 + 0.2 * 0.33) * 0.91), output[0][1], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8 * 0.91), output[1][0], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, (0.8 * 0.45 + 0.2 * 0.55) * 0.91), output[1][1], 0.00001);
    try std.testing.expectEqual(@as(u64, 0), renderer.dry_frames.load(.monotonic));
    const voice: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 0.25)));
    renderer.voice_target = &voice;
    renderer.voice_gain = 0.25;
    renderer.process(block);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1 * 0.91), output[0][0], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2 * 0.91), output[1][0], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, (0.8 * 0.45 + 0.2 * 0.55) * 0.91), output[1][1], 0.00001);
    // Ordinary playback scales only the active voice, leaving the backing intact.
    controls[0][0] = -1;
    flags[0][1] = 0;
    renderer.process(block);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), output[0][0], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), output[0][1], 0.00001);
    controls[0][0] = 0.5;
    flags[0][1] = 2;
    renderer.separation = @splat(1);
    renderer.voice_target = null;
    renderer.voice_gain = 1;
    incoming_voice[1][0] = 1.6;
    renderer.process(block);
    try std.testing.expectApproxEqAbs(@as(f32, 0.995), output[1][0], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, (0.8 * 0.45 + 0.2 * 0.55) / 1.6), output[1][1] / output[1][0], 0.00001);
    available[0][0] = 0;
    renderer.process(block);
    try std.testing.expectEqual(@as(u64, 1), renderer.dry_frames.load(.monotonic));
}

test "a percussion bridge keeps drums moving while pitching stems trade places" {
    const automix = @import("../transition/automix.zig");
    const style = automix.MixStyle.read(210300);
    try std.testing.expectEqual(automix.MixStyle.percussion, style);
    try std.testing.expectEqual(automix.accompanimentTiming(10300, 96000, 48000, 0.35), automix.accompanimentTiming(210300, 96000, 48000, 0.35));
    for (0..101) |index| {
        const at = @as(f32, @floatFromInt(index)) / 100;
        const gains = style.weights(at, at, at, false);
        try std.testing.expectApproxEqAbs(@as(f32, 1), gains[0][1] + gains[1][1], 0.00001);
        try std.testing.expect(gains[0][2] == 0 or gains[1][2] == 0);
        try std.testing.expect(gains[0][3] == 0 or gains[1][3] == 0);
    }
}

test "AutoMix overlap preserves coherent stereo and blends independent channels linearly" {
    const dsp = @import("../nodes/dsp.zig");
    const same: stereo = .{ 0.8, -0.4 };
    const result = dsp.autoMix(same, same, 0.5, 1);
    for (same, result) |expected, actual| try std.testing.expectApproxEqAbs(expected, actual, 0.0001);
    const separate = dsp.autoMix(.{ 0.5, 0 }, .{ 0, 0.5 }, 0.5, 1);
    try std.testing.expectEqual(stereo{ 0.25, 0.25 }, separate);
}

test "AutoMix accepts a short outro cue at native tempo even with tagged BPM" {
    const automix = @import("../transition/automix.zig");
    const lead = (automix.Track{ .bpm = 100 }).withAnalysis(&.{ 0, -1, 0, 98750 });
    const next = (automix.Track{ .bpm = 104 }).withAnalysis(&.{ 0, -1, 0, 0 });
    const plan = automix.Schedule.plan(48000, 4800000, 192000, lead, next);
    try std.testing.expectEqual(@as(u64, 4740000), plan.start);
    try std.testing.expectEqual(@as(u64, 0), plan.incoming_offset);
    try std.testing.expectEqual(@as(f32, 1), plan.outgoingSpeed(plan.end));
    try std.testing.expectEqual(@as(f32, 1), plan.incomingSpeed(plan.start));
}

test "the natural-ending AutoMix fallback can enter beyond a verified silent leader" {
    const Schedule = @import("../transition/automix.zig").Schedule;
    const plan = Schedule.plan(48000, 4800000, 192000, .{}, .{ .cue_ms = 10500 });
    try std.testing.expectEqual(@as(u64, 504000), plan.incoming_offset);
}

test "a quiet intro keeps the old song at the front until the audible handoff" {
    const style = @import("../transition/automix.zig").MixStyle.quiet_intro;
    try std.testing.expectEqual(@as(f32, 0), style.mixProgress(0, 6));
    try std.testing.expectApproxEqAbs(@as(f32, 0.34), style.mixProgress(0.75, 6), 0.00001);
    try std.testing.expect(style.mixProgress(0.94, 6) > 0.65);
    try std.testing.expectEqual(@as(f32, 1), style.mixProgress(1, 6));
}

test "AutoMix respects a selected phrase boundary and prepares a later entry" {
    const automix = @import("../transition/automix.zig");
    const rate = 48000;
    const plan = automix.Schedule.plan(rate, rate * 100, rate * 4, .{ .bpm = 120, .cue_ms = 92400 }, .{ .cue_ms = 3200 });
    try std.testing.expectEqual(@as(u64, 4435200), plan.start);
    try std.testing.expectEqual(@as(u64, 153600), plan.incoming_offset);
    const Buffered = struct {
        consumed: usize = 0,
        pub fn skipIncoming(self: *@This(), frames: usize) usize {
            const count = @min(frames, 6000);
            self.consumed += count;
            return count;
        }
        pub fn readIncoming(self: *@This()) !?stereo {
            const value: f32 = @floatFromInt(self.consumed);
            self.consumed += 1;
            return .{ value, value };
        }
    };
    var cursor: @import("../nodes/time_stretch.zig").Cursor = .{};
    var reader: Buffered = .{};
    cursor.reset(plan.incoming_offset);
    for (0..30) |_| {
        if (cursor.prime(&reader)) break;
    }
    try std.testing.expectEqual(@as(usize, 153600), reader.consumed);
    try std.testing.expectEqual(stereo{ 153600, 153600 }, (try cursor.next(&reader, 480, 1, 1)).?);
}

const SineSource = struct {
    frame: u64 = 0,

    pub fn readIncoming(self: *SineSource) !?stereo {
        const phase = 2 * std.math.pi * 440 * @as(f64, @floatFromInt(self.frame)) / 48000;
        self.frame += 1;
        const pcm: f32 = @floatCast(@sin(phase));
        return .{ pcm, pcm };
    }
};

test "sing shifts the tone in semitones while the media clock stays at unity" {
    for ([_]f32{ -6, -1, 1, 6 }) |step| {
        var cursor: @import("../nodes/time_stretch.zig").Cursor = .{};
        var reader: SineSource = .{};
        cursor.reset(0);
        const ratio = @exp2(step / 12);
        var crossings: usize = 0;
        var previous: f32 = 0;
        for (0..48000) |_| {
            const sample = (try cursor.next(&reader, 480, 1, ratio)).?;
            try std.testing.expectEqual(sample[0], sample[1]);
            if (previous <= 0 and sample[0] > 0) crossings += 1;
            previous = sample[0];
        }
        try std.testing.expectApproxEqAbs(440 * ratio, @as(f32, @floatFromInt(crossings)), 2);
        try std.testing.expectEqual(@as(u64, 48000), cursor.position());
    }
}

test "AutoMix changes media speed without moving a tone to the varispeed frequency" {
    for ([_]f32{ 0.85, 1.18 }) |tempo| {
        var cursor: @import("../nodes/time_stretch.zig").Cursor = .{};
        var reader: SineSource = .{};
        cursor.reset(0);
        var original: [2]f64 = @splat(0);
        var shifted: [2]f64 = @splat(0);
        const frames = 24000;
        for (0..frames) |i| {
            const sample = (try cursor.next(&reader, 480, tempo, 1)).?;
            const phase = 2 * std.math.pi * 440 * @as(f64, @floatFromInt(i)) / 48000;
            original[0] += sample[0] * @sin(phase);
            original[1] += sample[0] * @cos(phase);
            shifted[0] += sample[0] * @sin(phase * tempo);
            shifted[1] += sample[0] * @cos(phase * tempo);
        }
        const magnitude = @sqrt(original[0] * original[0] + original[1] * original[1]);
        const shifted_magnitude = @sqrt(shifted[0] * shifted[0] + shifted[1] * shifted[1]);
        try std.testing.expect(magnitude > frames * 0.4);
        try std.testing.expect(magnitude > shifted_magnitude * 10);
        try std.testing.expectApproxEqAbs(@as(f64, frames) * tempo, @as(f64, @floatFromInt(cursor.position())), 1);
    }
}

test "AutoMix time stretch keeps stereo side energy during grain splices" {
    const WideSource = struct {
        frame: usize = 0,

        pub fn readIncoming(self: *@This()) !?stereo {
            const phase = 2 * std.math.pi * @as(f64, @floatFromInt(self.frame)) / 48000;
            self.frame += 1;
            const mid: f32 = @floatCast(0.52 * @sin(440 * phase));
            const side: f32 = @floatCast(0.18 * @sin(660 * phase));
            return .{ mid + side, mid - side };
        }
    };
    for ([_]f32{ 0.95, 1.05 }) |tempo| {
        var cursor: @import("../nodes/time_stretch.zig").Cursor = .{};
        var reader: WideSource = .{};
        const frames = 24000;
        var side_energy: f64 = 0;
        for (0..frames) |_| {
            const sample = (try cursor.next(&reader, 480, tempo, 1)).?;
            const side = (sample[0] - sample[1]) / 2;
            side_energy += side * side;
        }
        try std.testing.expect(side_energy / frames > 0.014);
    }
}

const IdentityModel = struct {
    fn run(_: ?*anyopaque, input: *const [separator.input_size]f32, output: *[separator.output_size]f32, _: bool) callconv(.c) bool {
        @memset(output, 0);
        const spec = 4 * separator.fft_size / 2;
        for (0..separator.windows) |window| {
            @memcpy(output[window * spec * 4 ..][0..spec], input[window * spec ..][0..spec]);
        }
        return true;
    }
    fn close(_: ?*anyopaque) callconv(.c) void {}
};
const separator = @import("../nodes/separation.zig");

test "the streaming STFT recovers stereo with the model lookbehind and four independent outputs" {
    const model = try separator.Separator.create(a, .{ .context = null, .infer = IdentityModel.run, .close = IdentityModel.close });
    const kernel = model.kernel();
    defer kernel.close(kernel.context);
    var input: [separator.frames]stereo = undefined;
    for (&input, 0..) |*sample, i| {
        const phase = 0.11 * @as(f32, @floatFromInt(i));
        sample.* = .{ @sin(phase), 0.5 * @cos(phase) };
    }
    var result: [separator.frames]@import("async.zig").StemFrame = undefined;
    try std.testing.expect(kernel.process(kernel.context, &input, &result, true));
    for (result[separator.lookbehind..], input[0 .. separator.frames - separator.lookbehind]) |stems, original| {
        try std.testing.expectApproxEqAbs(original[0], stems[0][0], 0.0002);
        try std.testing.expectApproxEqAbs(original[1], stems[0][1], 0.0002);
        for (stems[1..]) |stem| try std.testing.expectEqual(stereo{ 0, 0 }, stem);
    }
}

test "late transitions retain the selected pickup and avoid silent file padding" {
    const Schedule = @import("../transition/automix.zig").Schedule;
    const rate = 48000;
    var plan = Schedule.handoff(rate, 100 * rate, 88000, 92000, 1250).?;
    try std.testing.expect(!plan.recoverLate(88 * rate + 100, 100 * rate, rate));
    try std.testing.expect(plan.recoverLate(89 * rate, 100 * rate, rate));
    try std.testing.expectEqual(@as(u64, 92 * rate), plan.end);
    try std.testing.expectEqual(@as(u64, 60000), plan.incoming_offset);
    try std.testing.expect(plan.early and plan.recovered);
    var missed = Schedule.handoff(rate, 100 * rate, 88000, 92000, 1250).?;
    try std.testing.expect(missed.recoverLate(93 * rate, 100 * rate, rate));
    try std.testing.expectEqual(@as(u64, 93 * rate + rate / 4), missed.end);
    var short = Schedule.handoff(rate, 100 * rate, 88000, 88050, 0).?;
    try std.testing.expect(short.recoverLate(88 * rate + rate / 20, 100 * rate, rate));
    try std.testing.expect(short.end > short.start);
    var eof = Schedule.handoff(rate, 100 * rate, 88000, 92000, 1250).?;
    try std.testing.expect(eof.recoverLate(100 * rate - 2000, 100 * rate, rate));
    try std.testing.expect(!eof.early and eof.end == 100 * rate);
}

test "dry handoff protects the outgoing voice until the incoming syllable" {
    const Window = @import("../transition/automix.zig").VocalWindow;
    try std.testing.expectEqual(@as(f32, 0), Window.dryProgress(0, 0));
    try std.testing.expectEqual(@as(f32, 1), Window.dryProgress(1, 1));
    try std.testing.expect(Window.dryProgress(0.8, 0) < 0.5);
    try std.testing.expect(Window.dryProgress(0.8, 1) > 0.8);
}

test "a final syllable can use a short cue ending exactly at EOF" {
    const Schedule = @import("../transition/automix.zig").Schedule;
    const plan = Schedule.plan(48000, 4800000, 192000, .{ .cue_ms = 99875 }, .{ .cue_ms = 200 });
    try std.testing.expectEqual(@as(u64, 6000), plan.end - plan.start);
    try std.testing.expectEqual(@as(u64, 9600), plan.incoming_offset);
}

test "matched instrumental loops use the same original PCM in both graphs" {
    const transition = @import("../nodes/transition.zig");
    const style = @import("../transition/automix.zig").MixStyle.read(500000);
    try std.testing.expect(style == .matched and style.usesOriginalPcm());
    const settings: std.atomic.Value(u32) = .init(0);
    var direct: transition.TransitionMixer = .{};
    var paired: transition.SeparatedMixer = .{ .settings = &settings };
    var output: [1]stereo = undefined;
    const empty = &[_]stereo{.{ 0, 0 }};
    const outgoing = &[_]stereo{.{ 0.8, 0 }};
    const incoming = &[_]stereo{.{ 0, 0.8 }};
    const progress = &[_]stereo{.{ 0.5, 0 }};
    const flags = &[_]stereo{.{ 0, 1 }};
    const styles = &[_]stereo{.{ 500000, 0 }};
    var block: g.Block = .{
        .format = .{ .sample_rate = 48000 },
        .first_frame = 0,
        .frames = 1,
        .inputs = &.{ outgoing, incoming, progress, flags },
        .outputs = &.{&output},
        .external = &.{ outgoing, incoming, progress, flags, empty, &.{.{ 1, 0 }}, styles },
    };
    direct.process(block);
    const expected = output[0];
    try std.testing.expectApproxEqAbs(@as(f32, 0.8 / @sqrt(2.0)), expected[0], 0.00001);
    block.inputs = &.{
        empty,    empty, empty,  empty, outgoing, empty,
        empty,    empty, empty,  empty, incoming, empty,
        progress, flags, styles,
    };
    paired.process(block);
    try std.testing.expectEqual(expected, output[0]);
    try std.testing.expectEqual(@as(u64, 0), paired.dry_frames.load(.monotonic));
}

const WideCopy = struct {
    source_address: usize = 0,
    seen: usize = 0,
    resets: usize = 0,

    pub fn process(self: *WideCopy, b: g.PcmBlock) void {
        self.source_address = @intFromPtr(b.inputs[0].ptr);
        self.seen += b.frames;
        self.resets += @intFromBool(b.discontinuity);
        @memcpy(b.outputs[0], b.inputs[0]);
    }
};

test "native 7.1.4 PCM retains ordered lanes with borrowed external storage" {
    const wide: g.Layout = .seven_one_four;
    var source: g.External = .{ .port = 0 };
    var copy: WideCopy = .{};
    var input_node = g.Node.bind(&source, &.{}, 1);
    input_node.output_layouts = &.{wide};
    var copier = g.Node.bindPcm(&copy, &.{.{ .node = 0 }}, 1);
    copier.input_layouts = &.{wide};
    copier.output_layouts = &.{wide};
    const plan = try g.compile(a, .{ .sample_rate = 48000, .layout = wide }, &.{ input_node, copier }, &.{.{ .node = 1 }});
    defer plan.destroy();

    var input: [12 * 31]f32 = undefined;
    var output: [input.len]f32 = undefined;
    for (&input, 0..) |*sample, i| sample.* = @floatFromInt(i);
    plan.pullPcm(200, 31, &.{&input}, &.{&output});
    try std.testing.expectEqual(@intFromPtr(&input), copy.source_address);
    try std.testing.expectEqualSlices(f32, &input, &output);
    try std.testing.expectEqual(@as(usize, 0), plan.latency);
    try std.testing.expectEqual(@as(usize, 6 * g.block_frames), plan.buffers.len);
}

test "edge-local wide PCM reorders speakers and rejects implicit downmix" {
    const reversed: g.Layout = .{ .custom = try g.SpeakerLayout.init(&.{
        .top_back_right, .top_back_left, .top_front_right, .top_front_left,
        .side_right,     .side_left,     .lfe,             .front_center,
        .front_right,    .front_left,
    }) };
    var source: g.External = .{ .port = 0 };
    var input_node = g.Node.bind(&source, &.{}, 1);
    input_node.output_layouts = &.{reversed};
    const sink = &[_]g.Port{.{ .node = 0 }};
    const plan = try g.compile(a, .{ .sample_rate = 48000, .layout = .five_one_four }, &.{input_node}, sink);
    defer plan.destroy();
    var output: [10]f32 = undefined;
    plan.pullPcm(0, 1, &.{&.{ 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 }}, &.{&output});
    try std.testing.expectEqualSlices(f32, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 }, &output);
    try std.testing.expectError(error.UnsupportedLayoutConversion, g.compile(a, .{ .sample_rate = 48000 }, &.{input_node}, sink));
    try std.testing.expectError(error.InvalidSpeakerLayout, g.SpeakerLayout.init(&.{ .side_left, .side_left }));
}

test "wide PCM fixed blocks and rate edges preserve phase per channel and reset on seek" {
    const layout: g.Layout = .seven_one;
    var source: g.External = .{ .port = 0 };
    var input_node = g.Node.bind(&source, &.{}, 1);
    input_node.output_layouts = &.{layout};
    var copy: WideCopy = .{};
    var kernel = g.Node.bindPcm(&copy, &.{.{ .node = 0 }}, 1);
    kernel.sample_rate = 44100;
    kernel.quantum = 32;
    kernel.input_layouts = &.{layout};
    kernel.output_layouts = &.{layout};
    const plan = try g.compile(a, .{ .sample_rate = 48000, .layout = layout }, &.{ input_node, kernel }, &.{.{ .node = 1 }});
    defer plan.destroy();

    var input: [97 * 8]f32 = undefined;
    for (&input, 0..) |*sample, i| sample.* = @as(f32, @floatFromInt(i % 8)) / 8;
    var output: [input.len]f32 = undefined;
    for (0..16) |i| plan.pullPcm(i * 97, 97, &.{&input}, &.{&output});
    for (output[96 * 8 ..], input[96 * 8 ..]) |sample, original| {
        try std.testing.expectApproxEqAbs(original, sample, 0.0001);
    }
    try std.testing.expect(plan.latency > 32);
    try std.testing.expectEqual(@as(usize, 1), copy.resets);
    try std.testing.expectEqual(@as(usize, 1408), copy.seen);

    plan.resetDelays();
    @memset(&input, 0);
    plan.pullPcm(10000, 97, &.{&input}, &.{&output});
    for (output) |sample| try std.testing.expectEqual(@as(f32, 0), sample);
    try std.testing.expectEqual(@as(usize, 2), copy.resets);
}

test "a compiled object source edge renders into the same wide PCM path as a channel source" {
    const spatial = @import("../spatial/objects.zig");
    const layout: g.Layout = .five_one_four;
    var renderer = try @import("../spatial/vbap.zig").Renderer.init(a, layout, &.{});
    defer renderer.deinit(a);
    var adapter = try g.SpeakerInput.init(&renderer, null);
    var copy: WideCopy = .{};
    var pcm = g.Node.bindPcm(&copy, &.{.{ .node = 0 }}, 1);
    pcm.input_layouts = &.{layout};
    pcm.output_layouts = &.{layout};
    const plan = try g.compile(a, .{ .sample_rate = 48000, .layout = layout }, &.{ g.Node.bindSpeakerInput(&adapter, 0), pcm }, &.{.{ .node = 1 }});
    defer plan.destroy();

    // A single explicit position at top-front-left, not a manufactured
    // "Atmos object" or a guessed channel index.
    const keys: []const spatial.Keyframe = &.{.{ .frame = 4000, .position = .{ 1, 1, @sqrt(@as(f32, 2)) } }};
    const scene = try adapter.prepare(.{
        .first_frame = 4000,
        .frames = 2,
        .planes = &.{.{ .id = 19, .samples = &.{ 1, 0.5 }, .keys = keys }},
    });
    var output: [2 * 10]f32 = undefined;
    plan.pullSignals(100, 2, &.{.{ .objects = scene }}, &.{&output});
    try std.testing.expectEqual(@as(usize, 2), copy.seen);
    try std.testing.expectApproxEqAbs(@as(f32, 1), output[6], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), output[16], 0.00001);
    try std.testing.expectEqual(@as(f32, 0), output[3]);
    try std.testing.expectEqual(@as(f32, 0), output[13]);
}

test "ambisonic ingress decodes first-order planar ACN/SN3D without feeding LFE" {
    const layout: g.Layout = .five_one;
    var ingress = try g.AmbisonicInput.init(1, layout, &.{});
    const plan = try g.compile(a, .{ .sample_rate = 48000, .layout = layout }, &.{g.Node.bindAmbisonicInput(&ingress, 0)}, &.{.{ .node = 0 }});
    defer plan.destroy();
    const scene = try ingress.prepare(1, &.{ &.{1}, &.{0}, &.{0}, &.{0} });
    var output: [6]f32 = undefined;
    plan.pullSignals(400, 1, &.{.{ .ambisonics = scene }}, &.{&output});
    try std.testing.expectEqualSlices(f32, &.{ 0.2, 0.2, 0.2, 0, 0.2, 0.2 }, &output);
}

test "binaural graph uses the calibrated monotonic pose and preserves presentation-frame counts" {
    const hrtf = @import("../spatial/hrtf.zig");
    const pose = @import("../spatial/head_pose.zig");
    const spatial = @import("../spatial/objects.zig");
    const bank: hrtf.Bank = .{
        .sample_rate = 48000,
        .taps = 1,
        .directions = &.{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = -1, .z = 0 } },
        .impulse = &.{ .{ 1, 0 }, .{ 0, 1 } },
    };
    var provider = try pose.HeadPoseProvider.init(.{});
    const s = @sqrt(@as(f32, 0.5));
    try std.testing.expect(provider.push(100_000_000, .{ .w = s, .x = 0, .y = 0, .z = s }));
    var ingress = try g.BinauralInput.init(a, &bank, 48000, 1, null, .mute, &provider);
    defer ingress.deinit(a);
    const nodes = &[_]g.Node{g.Node.bindBinauralInput(&ingress, 0)};
    const outputs = &[_]g.Port{.{ .node = 0 }};
    try std.testing.expectError(error.HrirSampleRateMismatch, g.compile(a, .{ .sample_rate = 44100 }, nodes, outputs));
    const plan = try g.compile(a, .{ .sample_rate = 48000 }, nodes, outputs);
    defer plan.destroy();
    const keys: []const spatial.Keyframe = &.{.{ .frame = 99999, .position = .{ 1, 0, 0 } }};
    const scene = try ingress.prepare(.{
        .first_frame = 100000,
        .frames = 2,
        .planes = &.{.{ .id = 1, .samples = &.{ 1, 0.5 }, .keys = keys }},
    });
    var output: [4]f32 = undefined;
    plan.pullSignalsAt(400, 2, &.{.{ .binaural = scene }}, &.{&output}, 100_000_000);
    try std.testing.expectEqualSlices(f32, &.{ 0, 1, 0, 0.5 }, &output);
    plan.resetDelays();
    plan.pullSignalsAt(400, 2, &.{.{ .binaural = scene }}, &.{&output}, null);
    try std.testing.expectEqualSlices(f32, &.{ 1, 0, 0.5, 0 }, &output);
}

test "graph ACN/SN3D first-order headphone decode rotates against hardware pose" {
    const hrtf = @import("../spatial/hrtf.zig");
    const hoa = @import("../spatial/ambisonic_binaural.zig");
    const pose = @import("../spatial/head_pose.zig");
    const bank: hrtf.Bank = .{
        .sample_rate = 48000,
        .taps = 1,
        .directions = &.{
            .{ .x = 1, .y = 0, .z = 0 }, .{ .x = -1, .y = 0, .z = 0 },
            .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = -1, .z = 0 },
            .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 0, .z = -1 },
        },
        .impulse = &.{ .{ 1, 0 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 1 }, .{ 0, 0 }, .{ 0, 0 } },
    };
    try std.testing.expectError(error.UnsupportedOrder, hoa.Binaural.init(a, 2, &bank, 48000, 32));
    var renderer = try hoa.Binaural.init(a, 1, &bank, 48000, 32);
    defer renderer.deinit(a);
    var provider = try pose.HeadPoseProvider.init(.{});
    const s = @sqrt(@as(f32, 0.5));
    try std.testing.expect(provider.push(100_000_000, .{ .w = s, .x = 0, .y = 0, .z = s }));
    var ingress: g.AmbisonicBinauralInput = .{ .renderer = &renderer, .pose_provider = &provider };
    const plan = try g.compile(a, .{ .sample_rate = 48000 }, &.{g.Node.bindAmbisonicBinauralInput(&ingress, 0)}, &.{.{ .node = 0 }});
    defer plan.destroy();
    const signal = try ingress.prepare(6500, 1, &.{ &.{0}, &.{0}, &.{0}, &.{1} });
    var output: [2]f32 = undefined;
    plan.pullSignalsAt(50, 1, &.{.{ .ambisonic_binaural = signal }}, &.{&output}, 100_000_000);
    try std.testing.expectApproxEqAbs(@as(f32, 0), output[0], 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), output[1], 0.00001);
    plan.resetDelays();
    plan.pullSignalsAt(50, 1, &.{.{ .ambisonic_binaural = signal }}, &.{&output}, null);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, 0 }, &output);
}

const Discrete = struct {
    checked: usize = 0,
    pub fn process(self: *Discrete, b: g.Block) void {
        for (b.inputs[0], b.outputs[0]) |flags, *out| {
            std.debug.assert(flags[0] == 0 or flags[0] == 16 or flags[0] == 255);
            self.checked += @intFromBool(flags[0] == 16 or flags[0] == 255);
            out.* = flags;
        }
    }
};

test "control rate conversion preserves packed flag values instead of filtering them as PCM" {
    var input: g.External = .{ .port = 0 };
    var transform: Discrete = .{};
    var control = g.Node.bind(&input, &.{}, 1);
    control.output_signals = &.{.control};
    var node = g.Node.bind(&transform, &.{.{ .node = 0 }}, 1);
    node.sample_rate = 48000;
    const output = &[_]g.Port{.{ .node = 1 }};
    const format = g.Format{ .sample_rate = 44100 };
    try std.testing.expectError(error.SignalTypeMismatch, g.compile(a, format, &.{ control, node }, output));
    node.input_signals = &.{.control};
    const plan = try g.compile(a, format, &.{ control, node }, output);
    defer plan.destroy();
    var pattern: [97]stereo = undefined;
    for (&pattern, 0..) |*sample, i| sample.* = .{ if (i % 3 == 0) 16 else 255, 0 };
    var out: [97]stereo = undefined;
    for (0..10) |i| plan.pull(87 + i * 97, 97, &.{&pattern}, &.{&out});
    try std.testing.expect(transform.checked > 900);
}

test "neutral processor folds only its own input before SRC" {
    var source: g.External = .{ .port = 0 };
    var src = g.Node.bind(&source, &.{}, 1);
    src.output_layouts = &.{.five_one};
    var copy: WideCopy = .{};
    var processor = g.Node.bindPcm(&copy, &.{.{ .node = 0 }}, 1);
    processor.input_mix = &.{.neutral};
    processor.sample_rate = 48000;
    const plan = try g.compile(a, .{ .sample_rate = 44100 }, &.{ src, processor }, &.{.{ .node = 1 }});
    defer plan.destroy();
    try std.testing.expect(plan.neutral_inputs.isSet(0));
    try std.testing.expect(!plan.neutral_inputs.isSet(1));
    var input: [64 * 6]f32 = undefined;
    for (0..64) |i| @memcpy(input[i * 6 ..][0..6], &[_]f32{ 0, 0, 0.5, 1, 0.25, 0 });
    var out: [64 * 2]f32 = undefined;
    for (0..12) |i| plan.pullPcm(i * 64, 64, &.{&input}, &.{&out});
    try std.testing.expectApproxEqAbs(@as(f32, 0.75 / @sqrt(2.0)), out[64], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 / @sqrt(2.0)), out[65], 0.001);
}

test "compiled AutoMix applies one HRTF to the ordinary lane and keeps the promoted FIR history" {
    const playback = @import("../nodes/playback.zig");
    const presentation = @import("../nodes/program_presentation.zig");
    const hrtf = @import("../spatial/hrtf.zig");
    const bank: hrtf.Bank = .{
        .sample_rate = 48000,
        .taps = 2,
        .directions = &.{.{ .x = 1, .y = 0, .z = 0 }},
        .impulse = &.{ .{ 0.5, -0.25 }, .{ 0.125, 0.75 } },
    };
    const eq = std.atomic.Value(u32).init(0);
    const dry_pcm = [_]g.Stereo{ .{ 0.2, 0 }, .{ 0.2, 0 } };
    const preserved = [_]g.Stereo{ .{ 0.1, -0.06 }, .{ 0.1, -0.06 } };
    const dry_after_hrir = [_]g.Stereo{ .{ 0.1, -0.05 }, .{ 0.125, 0.1 } };
    const control: []const g.Stereo = &.{ .{ 0.25, 0 }, .{ 0.5, 0 } };
    const automix: []const g.Stereo = &.{ .{ 0, 1 }, .{ 0, 1 } };
    const volume: []const g.Stereo = &.{ .{ 1, 0 }, .{ 1, 0 } };
    for ([_]bool{ false, true }) |dry_leads| {
        var nodes = playback.PlaybackNodes.init(&eq);
        var state = try presentation.State.init(a, .stereo, 48000, &bank, null, null);
        defer state.deinit(a);
        nodes.enablePresentation();
        nodes.program_presentation.state = &state;
        const plan = try nodes.compile(a, 48000, false, null);
        defer plan.destroy();
        const dry_tag = presentation.laneToken(42, false, false);
        const authored_tag = presentation.laneToken(17, true, false);
        const tags: g.Stereo = if (dry_leads) .{ dry_tag, authored_tag } else .{ authored_tag, dry_tag };
        const routes: [2]g.Stereo = @splat(tags);
        var out: [2]g.Stereo = undefined;
        const unused: [2]g.Stereo = @splat(.{ 0, 0 });
        plan.pull(0, 2, &.{
            if (dry_leads) &dry_pcm else &preserved,
            if (dry_leads) &preserved else &dry_pcm,
            control,
            automix,
            &unused,
            volume,
            &unused,
            &unused,
            &routes,
        }, &.{&out});
        for (out, 0..) |actual, i| {
            const t = control[i][0];
            const fraction = t * t * t * (10 + t * (6 * t - 15));
            const lead = if (dry_leads) dry_after_hrir[i] else preserved[i];
            const next = if (dry_leads) preserved[i] else dry_after_hrir[i];
            for (0..2) |ear| try std.testing.expectApproxEqAbs((1 - fraction) * lead[ear] + fraction * next[ear], actual[ear], 0.000001);
        }
        if (dry_leads) continue;
        // The just-promoted ordinary generation moves from right control
        // slot to left. Its prior input still produces the second HRIR tap.
        var promotion: [1]g.Stereo = undefined;
        const silence: []const g.Stereo = &.{.{ 0, 0 }};
        plan.pull(2, 1, &.{ silence, silence, &.{.{ -1, 0 }}, silence, &unused, volume[0..1], &unused, &unused, &.{.{ dry_tag, 0 }} }, &.{&promotion});
        try std.testing.expectApproxEqAbs(@as(f32, 0.025), promotion[0][0], 0.000001);
        try std.testing.expectApproxEqAbs(@as(f32, 0.15), promotion[0][1], 0.000001);
        // Likewise an actual generation change must clear the prior FIR.
        plan.pull(3, 1, &.{ silence, silence, &.{.{ -1, 0 }}, silence, &unused, volume[0..1], &unused, &unused, &.{.{ presentation.laneToken(43, false, false), 0 }} }, &.{&promotion});
        try std.testing.expectEqual(g.Stereo{ 0, 0 }, promotion[0]);
    }
}

test "paired separator fallback delays provenance with PCM and preserves the authored lane" {
    const playback = @import("../nodes/playback.zig");
    const presentation = @import("../nodes/program_presentation.zig");
    const hrtf = @import("../spatial/hrtf.zig");
    const async = @import("async.zig");
    const Probe = struct {
        saw_input: std.atomic.Value(bool) = .init(false),
        fn infer(context: *anyopaque, pcm: []const g.Stereo, _: []async.StemFrame, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            for (pcm) |sample| {
                if (@abs(sample[0]) > 0.001 or @abs(sample[1]) > 0.001) {
                    self.saw_input.store(true, .release);
                    break;
                }
            }
            return false;
        }
        fn close(_: *anyopaque) void {}
        fn kernel(self: *@This()) async.Kernel {
            return .{ .context = self, .process = infer, .close = close, .chunk_frames = 16 };
        }
    };
    const bank: hrtf.Bank = .{
        .sample_rate = 48000,
        .taps = 2,
        .directions = &.{.{ .x = 1, .y = 0, .z = 0 }},
        .impulse = &.{ .{ 0.5, -0.25 }, .{ 0.125, 0.75 } },
    };
    const eq = std.atomic.Value(u32).init(0);
    for ([_]bool{ false, true }) |ordinary_first| {
        var probe_a: Probe = .{};
        var probe_b: Probe = .{};
        const lead = try async.Async.create(a, probe_a.kernel(), 64, 1024);
        var lead_alive = true;
        defer if (lead_alive) lead.release();
        const follow = try async.Async.create(a, probe_b.kernel(), 64, 1024);
        var follow_alive = true;
        defer if (follow_alive) follow.release();
        var nodes = playback.PlaybackNodes.init(&eq);
        var state = try presentation.State.init(a, .stereo, 48000, &bank, null, null);
        defer state.deinit(a);
        nodes.enablePresentation();
        nodes.program_presentation.state = &state;
        const plan = try nodes.compileSeparated(a, 48000, lead, follow);
        var plan_alive = true;
        defer if (plan_alive) plan.destroy();
        try std.testing.expect(plan.latency >= 64);
        const n = g.block_frames;
        const dry: [n]g.Stereo = @splat(.{ 0.2, 0 });
        const authored: [n]g.Stereo = @splat(.{ 0.1, -0.06 });
        const envelopes: [n]g.Stereo = @splat(.{ 0.5, 0.5 });
        const flags: [n]g.Stereo = @splat(.{ 0, 2 });
        const volume: [n]g.Stereo = @splat(.{ 1, 0 });
        const zero: [n]g.Stereo = @splat(.{ 0, 0 });
        const epoch: [n]g.Stereo = @splat(.{ 8, 0 });
        const dry_token = presentation.laneToken(8, false, false);
        const authored_token = presentation.laneToken(9, true, false);
        const routes: [n]g.Stereo = @splat(if (ordinary_first) .{ dry_token, authored_token } else .{ authored_token, dry_token });
        var out: [n]g.Stereo = undefined;
        var frame: u64 = 0;
        var settled: usize = 0;
        while (frame < plan.latency + 3 * n) : (frame += n) {
            plan.pull(frame, n, &.{
                if (ordinary_first) &dry else &authored,
                if (ordinary_first) &authored else &dry,
                &envelopes,
                &flags,
                &zero,
                &volume,
                &zero,
                &epoch,
                &routes,
            }, &.{&out});
            for (out, 0..) |s, i| {
                const now = frame + i;
                if (now < plan.latency) {
                    try std.testing.expectEqual(g.Stereo{ 0, 0 }, s);
                } else if (now >= plan.latency + 2) {
                    // Neither mock ever publishes a valid stem. Delay-aligned
                    // dry fallback is preserved: ((.125,.1)+(.1,-.06))/2.
                    try std.testing.expectApproxEqAbs(@as(f32, 0.1125), s[0], 0.000002);
                    try std.testing.expectApproxEqAbs(@as(f32, 0.02), s[1], 0.000002);
                    settled += 1;
                }
            }
        }
        try std.testing.expect(settled >= n);
        try std.testing.expect(nodes.separated_mixer.dry_frames.load(.monotonic) >= n);
        const ordinary = if (ordinary_first) &probe_a else &probe_b;
        const authored_probe = if (ordinary_first) &probe_b else &probe_a;
        // Both workers consume the stream; do not let a sleeping mock make
        // the authored isolation check pass vacuously.
        for (0..1000) |_| {
            if (ordinary.saw_input.load(.acquire) and lead.stats().input_waiting_frames == 0 and
                follow.stats().input_waiting_frames == 0) break;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        try std.testing.expect(ordinary.saw_input.load(.acquire));
        try std.testing.expectEqual(@as(u32, 0), lead.stats().input_waiting_frames);
        try std.testing.expectEqual(@as(u32, 0), follow.stats().input_waiting_frames);
        // Join both mock workers after they consume their queues, so a
        // source already popped by the worker cannot race the assertion.
        plan_alive = false;
        plan.destroy();
        lead_alive = false;
        lead.release();
        follow_alive = false;
        follow.release();
        try std.testing.expect(!authored_probe.saw_input.load(.acquire));
    }
}

test "final device graph folds LFE only when needed and applies transport and peak safety once" {
    const sink = @import("../output/sink.zig");
    const Stage = @import("../output/stage.zig").Stage;
    const no_sub = try Stage.create(a, try sink.Mapper.init(.five_one, .stereo, .fold_to_stereo), 48000);
    defer no_sub.destroy();
    const reordered: g.Layout = .{ .custom = try g.SpeakerLayout.init(&.{ .front_center, .front_left, .front_right, .lfe, .side_right, .side_left }) };
    const sub = try Stage.create(a, try sink.Mapper.init(.five_one, reordered, .direct), 48000);
    defer sub.destroy();

    const bed = [_]f32{ 0.125, 0, 0, 0.25, 0, 0, 0, 0, 0, 0, 0, 0 };
    const gains = [_]f32{ 0.25, 0.75 };
    var first: [4]f32 = undefined;
    var discrete: [12]f32 = undefined;
    no_sub.render(0, &bed, &first, &gains, false);
    sub.render(0, &bed, &discrete, &gains, false);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0.03125, 0, 0.0625, 0, 0, 0, 0, 0, 0, 0, 0 }, &discrete);
    // Independent bilinear 120 Hz, Q=sqrt(0.5) two-pole onset from rest.
    const t = @tan(@as(f64, std.math.pi) * 120 / 48000);
    const normalize = 1 + @sqrt(2.0) * t + t * t;
    const b0 = t * t / normalize;
    const b1 = 2 * b0;
    const a1 = 2 * (t * t - 1) / normalize;
    const input: f64 = 0.125 / @sqrt(2.0);
    const first_bass: f32 = @floatCast(b0 * input * 0.25);
    const next_bass: f32 = @floatCast((b1 - a1 * b0) * input * 0.75);
    try std.testing.expectApproxEqAbs(@as(f32, 0.03125) + first_bass, first[0], 0.000001);
    try std.testing.expectApproxEqAbs(first_bass, first[1], 0.000001);
    try std.testing.expectApproxEqAbs(next_bass, first[2], 0.000001);
    try std.testing.expectApproxEqAbs(next_bass, first[3], 0.000001);

    const stereo_stage = try Stage.create(a, try sink.Mapper.init(.stereo, .stereo, .direct), 48000);
    defer stereo_stage.destroy();
    var out: [2]f32 = undefined;
    stereo_stage.render(0, &.{ 0.3, 1.5 }, &out, &.{0.8}, true);
    // A second pass through this curve would be strictly smaller.
    const peak: f32 = 0.88 + 0.09 * (0.32 / (0.09 + 0.32));
    try std.testing.expectApproxEqAbs(peak, out[1], 0.000001);
    try std.testing.expectApproxEqAbs(0.2 * peak, out[0], 0.000001);
    stereo_stage.render(1, &.{ 0.37, 0 }, &out, null, false);
    try std.testing.expectEqual([2]f32{ 0.37, 0 }, out);
}

test "legacy wide headphone Program renders a dry LFE-preserving channel bed" {
    const presentation = @import("../nodes/program_presentation.zig");
    const hrtf = @import("../spatial/hrtf.zig");
    // An asymmetric direct HRIR would expose routing LFE to that path.
    const bank: hrtf.Bank = .{ .sample_rate = 48000, .taps = 2, .directions = &.{.{ .x = 1, .y = 0, .z = 0 }}, .impulse = &.{ .{ 0.5, -0.25 }, .{ 0.125, 0.75 } } };
    var state = try presentation.State.init(a, .five_one, 48000, &bank, null, null);
    defer state.deinit(a);
    var input: [12]f32 = @splat(0);
    input[3] = 0.25;
    var out: [4]f32 = undefined;
    state.renderWide(0, null, &input, &out);
    const k = @tan(@as(f64, std.math.pi) * 120 / 48000);
    const divisor = 1 + @sqrt(2.0) * k + k * k;
    const b0 = k * k / divisor;
    const a1 = 2 * (k * k - 1) / divisor;
    const folded: f64 = 0.125 / @sqrt(2.0);
    const first: f32 = @floatCast(b0 * folded);
    const second: f32 = @floatCast((2 - a1) * b0 * folded);
    try std.testing.expectApproxEqAbs(first, out[0], 0.0000001);
    try std.testing.expectApproxEqAbs(second, out[2], 0.0000001);
    try std.testing.expectEqual(out[0], out[1]);
    try std.testing.expectEqual(out[2], out[3]);
}
