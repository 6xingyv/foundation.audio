const std = @import("std");
const graph = @import("../graph/graph.zig");
const dsp = @import("dsp.zig");
const stretch = @import("time_stretch.zig");
const Stereo = graph.Stereo;
const Frame = struct {
    dry: Stereo = @splat(0),
    vocal: Stereo = @splat(0),
    stems: [3]Stereo = @splat(@splat(0)),
    bed: Stereo = @splat(0),
    control: Stereo = @splat(0),
    loop_ms: f32 = 0,
    identity: f32 = 0,
    valid: bool = false,
};

/// The vocal keeps the presentation clock. Only the accompaniment reads
/// displaced, waveform-aligned grains. Both are recovered from the same dry PCM.
pub const Lane = struct {
    allocator: std.mem.Allocator,
    samples: []Frame,
    delay: usize,
    hop: usize,
    channel: usize,
    written: u64 = 0,
    phase: usize = 0,
    grain: u64 = 0,
    previous: u64 = 0,
    tracking: bool = false,
    drum_loop: []Stereo,
    loop_frame: usize = 0,
    identity: f32 = 0,

    pub fn create(a: std.mem.Allocator, rate: u32, channel: usize) !*Lane {
        const self = try a.create(Lane);
        errdefer a.destroy(self);
        const delay = @as(usize, rate) * stretch.stem_delay_ms / 1000;
        const hop = std.math.clamp(rate / 100, 32, 1920);
        const capacity = try std.math.ceilPowerOfTwo(usize, delay * 2 + hop * 4);
        const samples = try a.alloc(Frame, capacity);
        errdefer a.free(samples);
        const loop = try a.alloc(Stereo, if (channel == 0) @as(usize, rate) * 12 / 10 else 0);
        self.* = .{ .allocator = a, .samples = samples, .delay = delay, .hop = hop, .channel = channel, .drum_loop = loop };
        return self;
    }

    pub fn release(context: *anyopaque) void {
        const self: *Lane = @ptrCast(@alignCast(context));
        self.allocator.free(self.samples);
        self.allocator.free(self.drum_loop);
        self.allocator.destroy(self);
    }

    fn at(self: *const Lane, stamp: u64) Frame {
        if (stamp >= self.written or self.written - stamp > self.samples.len) return .{};
        return self.samples[@intCast(stamp & (self.samples.len - 1))];
    }

    fn alignment(self: *const Lane, expected: u64, reference: u64, identity: f32) u64 {
        const radius = self.hop / 4;
        var candidate = expected -| radius;
        var best = expected;
        var best_score: f32 = -2;
        const step = @max(1, self.hop / 80);
        while (candidate <= expected + radius) : (candidate += step) {
            var dot: f32 = 0;
            var source: f32 = 0;
            var target: f32 = 0;
            const stride = @max(1, self.hop / 20);
            var i: usize = 0;
            while (i < self.hop) : (i += stride) {
                const lead = self.at(reference + i);
                const next = self.at(candidate + i);
                if (lead.identity != identity or next.identity != identity) continue;
                const x = lead.bed;
                const y = next.bed;
                dot += x[0] * y[0] + x[1] * y[1];
                source += x[0] * x[0] + x[1] * x[1];
                target += y[0] * y[0] + y[1] * y[1];
            }
            const distance = @abs(@as(i64, @intCast(candidate)) - @as(i64, @intCast(expected)));
            const score = dot / @sqrt(@max(1e-12, source * target)) - 0.06 * @as(f32, @floatFromInt(distance)) / @as(f32, @floatFromInt(radius));
            if (score > best_score) {
                best_score = score;
                best = candidate;
            }
        }
        return best;
    }

    pub fn process(self: *Lane, b: graph.Block) void {
        if (b.discontinuity) {
            self.written = 0;
            self.tracking = false;
            self.loop_frame = 0;
        }
        const samples_per_ms = @as(f32, @floatFromInt(b.format.sample_rate)) / 1000;
        for (0..b.frames) |i| {
            const drum = b.inputs[2][i];
            const bass = b.inputs[3][i];
            const other = b.inputs[4][i];
            self.samples[@intCast(self.written & (self.samples.len - 1))] = .{
                .dry = b.inputs[0][i],
                .vocal = b.inputs[1][i],
                .stems = .{ drum, bass, other },
                .bed = .{ drum[0] + bass[0] + other[0], drum[1] + bass[1] + other[1] },
                .valid = b.inputs[5][i][0] > 0.9,
                .identity = if (b.inputs.len > 9) b.inputs[9][i][self.channel] else 0,
            };
            self.written += 1;
            self.samples[@intCast((self.written - 1) & (self.samples.len - 1))].loop_ms = b.inputs[8][i][1];
            if (self.written <= self.delay) {
                for (b.outputs) |port| port[i] = @splat(0);
                continue;
            }
            const nominal = self.written - self.delay - 1;
            const sample = self.at(nominal);
            if (self.identity != sample.identity) {
                self.identity = sample.identity;
                self.tracking = false;
                self.loop_frame = 0;
            }
            // Controls are read at the current graph stamp. The mixer will see
            // the same controls delayed by the lane's reported latency.
            const stored = self.control(nominal, b.inputs[6][i], b.inputs[7][i][self.channel]);
            const mix = stored[0];
            const offset_ms = std.math.clamp(stored[1], -stretch.stem_shift_ms, stretch.stem_shift_ms);
            var stems = sample.stems;
            if (mix > 0 and mix < 1 and @abs(offset_ms) > 0.1) {
                if (!self.tracking) {
                    self.tracking = true;
                    self.phase = 0;
                    self.grain = nominal;
                    self.previous = nominal -| self.hop;
                }
                if (self.phase == self.hop) {
                    self.previous = self.grain;
                    const expected: u64 = @intCast(@max(0, @as(i64, @intCast(nominal)) + @as(i64, @intFromFloat(offset_ms * samples_per_ms))));
                    self.grain = self.alignment(expected, self.previous + self.hop, sample.identity);
                    self.phase = 0;
                }
                const old = self.at(self.previous + self.hop + self.phase);
                const new = self.at(self.grain + self.phase);
                if (sample.valid and old.valid and new.valid and old.identity == sample.identity and new.identity == sample.identity) {
                    const fade = dsp.smoothProgress(@as(f32, @floatFromInt(self.phase)) / @as(f32, @floatFromInt(self.hop)));
                    const wet = dsp.smoothProgress(@min(@min(mix, 1 - mix) * 10, @abs(offset_ms) * 0.5));
                    for (&stems, old.stems, new.stems, sample.stems) |*out, x, y, original| {
                        for (out, x, y, original) |*lane, first, second, dry| {
                            lane.* += wet * (first * (1 - fade) + second * fade - dry);
                        }
                    }
                }
                self.phase += 1;
            } else {
                self.tracking = false;
            }
            const voice = if (sample.valid) sample.vocal else Stereo{ 0, 0 };
            b.outputs[0][i] = voice;
            const loop_frames: usize = @intFromFloat(@max(sample.loop_ms, 0) * samples_per_ms);
            if (sample.valid and self.channel == 0 and loop_frames > 0 and loop_frames <= self.drum_loop.len) {
                stems[0] = self.loopDrum(stems[0], loop_frames);
            } else {
                self.loop_frame = 0;
            }
            b.outputs[1][i] = if (sample.valid) stems[0] else @splat(0);
            b.outputs[2][i] = if (sample.valid) stems[1] else @splat(0);
            for (0..2) |side| {
                // Assign the model's reconstruction error to the harmonic
                // lane, so unity stem gains still reproduce the dry sample.
                b.outputs[3][i][side] = sample.dry[side] - voice[side] +
                    (if (sample.valid) stems[2][side] - sample.bed[side] else 0);
            }
            b.outputs[4][i] = sample.dry;
            b.outputs[5][i] = @splat(if (sample.valid) 1 else 0);
        }
    }

    fn loopDrum(self: *Lane, drum: Stereo, length: usize) Stereo {
        const frame = self.loop_frame;
        self.loop_frame += 1;
        if (frame < length) {
            self.drum_loop[frame] = drum;
            return drum;
        }
        const index = frame % length;
        const seam = self.hop / 2;
        if (index >= seam) return self.drum_loop[index];
        const wet = dsp.smoothProgress(@as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(seam)));
        const tail = self.drum_loop[length - 1];
        const repeated = self.drum_loop[index];
        return .{ tail[0] + wet * (repeated[0] - tail[0]), tail[1] + wet * (repeated[1] - tail[1]) };
    }

    fn control(self: *Lane, nominal: u64, mix: Stereo, offset: f32) Stereo {
        const mask = self.samples.len - 1;
        self.samples[@intCast((self.written - 1) & mask)].control = .{ mix[0], offset };
        return self.samples[@intCast(nominal & mask)].control;
    }
};

test "a displaced accompaniment leaves every vocal sample on its original clock" {
    const rate = 48000;
    const lane = try Lane.create(std.testing.allocator, rate, 0);
    defer Lane.release(lane);
    var out: [6][graph.block_frames]Stereo = undefined;
    var vocal: [graph.block_frames]Stereo = undefined;
    var bed: [graph.block_frames]Stereo = undefined;
    var dry: [graph.block_frames]Stereo = undefined;
    const zero: [graph.block_frames]Stereo = @splat(.{ 0, 0 });
    const valid: [graph.block_frames]Stereo = @splat(.{ 1, 1 });
    const control: [graph.block_frames]Stereo = @splat(.{ 0.53, 1 });
    const offset: [graph.block_frames]Stereo = @splat(.{ 22, 0 });
    var difference: f64 = 0;
    for (0..85) |block| {
        const first = block * graph.block_frames;
        for (0..graph.block_frames) |i| {
            vocal[i] = tone(first + i, 301);
            bed[i] = accompaniment(first + i);
            dry[i] = .{ vocal[i][0] + bed[i][0], vocal[i][1] + bed[i][1] };
        }
        lane.process(.{
            .format = .{ .sample_rate = rate },
            .first_frame = first,
            .frames = graph.block_frames,
            .inputs = &.{ &dry, &vocal, &bed, &zero, &zero, &valid, &control, &offset, &zero },
            .outputs = &.{ &out[0], &out[1], &out[2], &out[3], &out[4], &out[5] },
            .external = &.{},
        });
        if (first < lane.delay + 6000) continue;
        for (0..graph.block_frames) |i| {
            const expected = first + i - lane.delay;
            try std.testing.expectEqual(tone(expected, 301), out[0][i]);
            difference += @abs(out[1][i][0] - accompaniment(expected)[0]);
        }
    }
    try std.testing.expect(difference > 3);
}

test "the drum bridge captures and repeats the same beat without replaying other stems" {
    const lane = try Lane.create(std.testing.allocator, 48000, 0);
    defer Lane.release(lane);
    const beat = 24000;
    for (0..beat) |i| {
        const at: f32 = @floatFromInt(i);
        try std.testing.expectEqual(Stereo{ at, -at }, lane.loopDrum(.{ at, -at }, beat));
    }
    for (0..beat) |i| {
        const repeated = lane.loopDrum(.{ 0, 0 }, beat);
        if (i >= lane.hop / 2) {
            const at: f32 = @floatFromInt(i);
            try std.testing.expectEqual(Stereo{ at, -at }, repeated);
        }
    }
}

fn tone(frame: usize, period: f32) Stereo {
    const phase = @as(f32, @floatFromInt(frame)) * 2 * std.math.pi / period;
    return .{ 0.32 * @sin(phase), 0.27 * @cos(phase) };
}

fn accompaniment(frame: usize) Stereo {
    const envelope = 0.55 + 0.4 * @sin(@as(f32, @floatFromInt(frame)) * 2 * std.math.pi / 2117);
    const bed = tone(frame, 183);
    return .{ bed[0] * envelope, bed[1] * envelope };
}
