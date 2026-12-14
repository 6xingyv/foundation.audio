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
    pub fn process(self: *MonoKernel, b: g.Block) void {
        std.debug.assert(b.format.sample_rate == 24000 and b.frames == 32);
        self.seen += b.frames;
        for (b.inputs[0], b.outputs[0]) |sample, *out| {
            std.debug.assert(sample[1] == 0);
            out.* = sample;
        }
    }
};

test "sink negotiation inserts rate, layout and fixed block adapters only at conflicts" {
    var source: g.External = .{ .port = 0 };
    var kernel: MonoKernel = .{};
    var processor = g.Node.bind(&kernel, &.{.{ .node = 0 }}, 1);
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
    var renderer: mixer.SeparatedMixer = .{ .settings = &settings, .separation = 1 };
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
    renderer.separation = 1;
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
    try std.testing.expectEqual(automix.accompanimentTiming(10300, 96000, 48000, 0.35),
        automix.accompanimentTiming(210300, 96000, 48000, 0.35));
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
    fn sleep() void {}
};
const separator = @import("../nodes/separation.zig");

test "the streaming STFT recovers stereo with the model lookbehind and four independent outputs" {
    const model = try separator.Separator.create(a, .{ .context = null, .infer = IdentityModel.run, .close = IdentityModel.close });
    const kernel = model.kernel(IdentityModel.sleep);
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
        empty, empty, empty, empty, outgoing, empty,
        empty, empty, empty, empty, incoming, empty,
        progress, flags, styles,
    };
    paired.process(block);
    try std.testing.expectEqual(expected, output[0]);
    try std.testing.expectEqual(@as(u64, 0), paired.dry_frames.load(.monotonic));
}
