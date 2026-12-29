const std = @import("std");
const formats = @import("../graph/format.zig");
const hrtf = @import("hrtf.zig");
const objects = @import("objects.zig");
const nominalIn = @import("vbap.zig").nominalIn;
const pose = @import("head_pose.zig");
const RearCue = @import("rear_cue.zig").RearCue;
const ObjectRoom = @import("object_room.zig").Room;
const reflections = @import("early_reflections.zig");

const max_frames = 128;
const max_scene_objects = 64;
const spatial_quantum = 32;
const wet_slots = max_scene_objects + formats.max_channels;
// Two concurrently rendered track scenes have at most 24 wet emitters.
// Directional direct sound and LFE are never subject to this budget.
const wet_capacity = 12;
const WetGate = struct { gain: f32 = 0, requested: bool = false };
fn energy(samples: []const f32, offset: usize, step: usize, frames: usize) f32 {
    var sum: f32 = 0;
    for (0..frames) |i| {
        const raw = samples[offset + step * i];
        const clean = if (std.math.isFinite(raw)) std.math.clamp(raw, -1, 1) else 0;
        sum = @mulAdd(f32, clean, clean, sum);
    }
    return sum;
}
const center = hrtf.Direction{ .x = 1, .y = 0, .z = 0 };
const diffuse_left = hrtf.Direction{ .x = 0, .y = 1, .z = 0 };
const diffuse_right = hrtf.Direction{ .x = 0, .y = -1, .z = 0 };

const Lane = struct {
    fir: hrtf.Fir,
    id: ?u32 = null,
    active: bool = false,
    tail: usize = 0,
    cue: RearCue = .{},
    last_local: objects.Direction = .{ 1, 0, 0 },
    early: reflections.Source = .{},
};

const BedLane = struct { cue: RearCue = .{}, direction: objects.Direction, fir: ?hrtf.Fir, early: reflections.Source = .{} };

pub const LfePolicy = enum {
    mute,
    equal_power,
};

/// Software headphone rendering is an explicit route decision. Do not
/// construct this for a device that already spatializes stereo itself.
pub const Renderer = struct {
    sample_rate: u32,
    bed_layout: ?formats.Layout,
    pose_provider: ?*const pose.HeadPoseProvider,
    lfe_policy: LfePolicy,
    objects_lanes: []Lane,
    bed: []BedLane,
    diffuse: [2]hrtf.Fir,
    previous_pose: pose.RenderPose = .{},
    end_media_frame: ?u64 = null,
    early: ?reflections.Early = null,
    object_room: ?*ObjectRoom = null,
    diffuse_tail: usize = 0,
    wet: [wet_slots]WetGate = @splat(.{}),
    previous_wet_overload: bool = false,

    pub fn init(
        a: std.mem.Allocator,
        original: *const hrtf.Bank,
        sample_rate: u32,
        maximum: usize,
        bed_layout: ?formats.Layout,
        lfe_policy: LfePolicy,
        pose_provider: ?*const pose.HeadPoseProvider,
    ) !Renderer {
        return initWithBankPolicy(a, original, sample_rate, maximum, bed_layout, lfe_policy, pose_provider, true);
    }

    /// Only the bundled profile may opt into the derived ObjectRoom bank.
    /// A caller-selected bank supplies the direct, bed and wet filters.
    pub fn initWithBankPolicy(
        a: std.mem.Allocator,
        bank: *const hrtf.Bank,
        rate: u32,
        maximum: usize,
        bed_layout: ?formats.Layout,
        lfe_policy: LfePolicy,
        provider: ?*const pose.HeadPoseProvider,
        allow_builtin_derived_hrir: bool,
    ) !Renderer {
        return initMode(a, bank, rate, maximum, bed_layout, lfe_policy, provider, false, allow_builtin_derived_hrir);
    }

    /// Channel-authored PCM is an already mixed sound bed. Direct HRIR only;
    /// no artificial room, late send, rear cue or duplicate low-frequency bus.
    pub fn initDryBed(a: std.mem.Allocator, bank: *const hrtf.Bank, rate: u32, layout: formats.Layout, provider: ?*const pose.HeadPoseProvider) !Renderer {
        return initMode(a, bank, rate, 0, layout, .mute, provider, true, false);
    }

    fn initMode(
        a: std.mem.Allocator,
        original: *const hrtf.Bank,
        sample_rate: u32,
        maximum: usize,
        bed_layout: ?formats.Layout,
        lfe_policy: LfePolicy,
        pose_provider: ?*const pose.HeadPoseProvider,
        dry_bed: bool,
        allow_builtin_derived_hrir: bool,
    ) !Renderer {
        if (maximum > max_scene_objects) return error.TooManyObjects;
        if (sample_rate == 0 or sample_rate != original.sample_rate) return error.HrirSampleRateMismatch;
        const bed_size = if (bed_layout) |layout| size: {
            if (!layout.valid()) return error.InvalidBed;
            break :size layout.channels();
        } else 0;
        const room = if (allow_builtin_derived_hrir and maximum != 0 and original.model == .measured_grid and sample_rate == 48000)
            try ObjectRoom.create(a)
        else
            null;
        errdefer if (room) |r| r.destroy(a);
        const bank = if (room) |r| &r.bank else original;
        const objects_lanes = try a.alloc(Lane, maximum);
        errdefer a.free(objects_lanes);
        const smooth_frames = @max(spatial_quantum, sample_rate / 250);
        var object_init: usize = 0;
        errdefer for (objects_lanes[0..object_init]) |*lane| lane.fir.deinit(a);
        for (objects_lanes) |*lane| {
            lane.* = .{ .fir = try hrtf.Fir.init(a, bank, sample_rate, center, smooth_frames), .early = .{ .refresh_slot = @intCast(object_init) } };
            object_init += 1;
        }

        const bed = try a.alloc(BedLane, bed_size);
        errdefer a.free(bed);
        var bed_init: usize = 0;
        errdefer for (bed[0..bed_init]) |*lane| if (lane.fir) |*fir| fir.deinit(a);
        if (bed_layout) |layout| {
            for (layout.speakers(), bed) |channel, *lane| {
                if (channel == .lfe or channel == .lfe2) {
                    lane.* = .{ .direction = @splat(0), .fir = null };
                } else {
                    const direction = nominalIn(&layout, channel) orelse return error.MissingSpeakerGeometry;
                    lane.* = .{
                        .direction = direction,
                        .early = .{ .refresh_slot = @intCast(max_scene_objects + bed_init) },
                        .fir = try hrtf.Fir.init(a, bank, sample_rate, directionAsHrtf(direction), smooth_frames),
                    };
                }
                bed_init += 1;
            }
        }

        var left = try hrtf.Fir.init(a, bank, sample_rate, diffuse_left, smooth_frames);
        errdefer left.deinit(a);
        var right = try hrtf.Fir.init(a, bank, sample_rate, diffuse_right, smooth_frames);
        errdefer right.deinit(a);
        const early = if (!dry_bed and room == null and bank.model == .measured_grid) try reflections.Early.init(a, bank, max_frames) else null;
        return .{
            .sample_rate = sample_rate,
            .bed_layout = bed_layout,
            .pose_provider = pose_provider,
            .lfe_policy = lfe_policy,
            .objects_lanes = objects_lanes,
            .bed = bed,
            .diffuse = .{ left, right },
            .early = early,
            .object_room = room,
        };
    }

    pub fn deinit(self: *Renderer, a: std.mem.Allocator) void {
        for (self.objects_lanes) |*lane| lane.fir.deinit(a);
        a.free(self.objects_lanes);
        for (self.bed) |*lane| if (lane.fir) |*fir| fir.deinit(a);
        a.free(self.bed);
        for (&self.diffuse) |*fir| fir.deinit(a);
        if (self.early) |*early| early.deinit(a);
        if (self.object_room) |r| r.destroy(a);
    }

    pub fn effectTailFrames(self: *const Renderer) usize {
        const taps = self.diffuse[0].bank.taps -| 1;
        if (self.object_room) |r| return @max(r.early.effectTailFrames(), taps + RearCue.ringout, 48 + 11 * 32 + 31 + 31);
        if (self.early) |*early| return @max(taps, early.effectTailFrames());
        return taps;
    }

    pub fn reset(self: *Renderer) void {
        for (self.objects_lanes) |*lane| {
            lane.fir.reset();
            lane.id = null;
            lane.tail = 0;
            lane.early = .{ .refresh_slot = lane.early.refresh_slot };
        }
        for (self.bed) |*lane| {
            lane.cue = .{};
            lane.early = .{ .refresh_slot = lane.early.refresh_slot };
            if (lane.fir) |*fir| fir.reset();
        }
        for (&self.diffuse) |*fir| fir.reset();
        self.previous_pose = .{};
        self.end_media_frame = null;
        self.diffuse_tail = 0;
        self.wet = @splat(.{});
        self.previous_wet_overload = false;
        if (self.early) |*early| early.reset();
        if (self.object_room) |r| r.reset();
    }

    fn selectWet(self: *Renderer, block: objects.Block, assignments: []const Assignment) void {
        if (self.early == null and self.object_room == null) return;
        var scores: [wet_slots]f32 = @splat(0);
        var live: [wet_slots]bool = @splat(false);
        for (block.planes, assignments) |plane, assignment| {
            const lane = assignment.lane;
            const slot = lane.early.refresh_slot;
            if (assignment.fresh) self.wet[slot] = .{};
            live[slot] = true;
            var cursor: objects.Cursor = .{};
            const key = cursor.at(plane.keys, block.first_frame +| (block.frames / 2));
            const send = @min(4, key.gain) * @sqrt(1 - key.size);
            scores[slot] = energy(plane.samples, 0, 1, block.frames) * send * send;
        }
        if (block.bed) |bed| for (self.bed, 0..) |lane, channel| {
            if (lane.fir == null) continue;
            const slot = lane.early.refresh_slot;
            live[slot] = true;
            scores[slot] = energy(bed.interleaved, channel, self.bed.len, block.frames);
        };
        var occupied: usize = 0;
        var live_count: usize = 0;
        for (&self.wet, &scores, live) |*gate, *score, present| {
            if (!present) gate.gain = 0; // Already-emitted tails remain independent.
            live_count += @intFromBool(present);
            gate.requested = false;
            if (gate.gain > 0) {
                occupied += 1;
                score.* *= 1.1; // Smooth ranking around equal-energy sources.
            }
        }
        if (live_count <= wet_capacity) {
            for (&self.wet, live) |*gate, present| if (present) {
                gate.requested = true;
                if (!self.previous_wet_overload) gate.gain = 1;
            };
        } else {
            for (0..wet_capacity) |_| {
                var best: ?usize = null;
                for (scores, 0..) |score, i| if (score > 0 and (best == null or score > scores[best.?])) {
                    best = i;
                };
                const i = best orelse break;
                scores[i] = 0;
                if (self.wet[i].gain <= 0) {
                    if (occupied == wet_capacity) continue;
                    occupied += 1;
                }
                self.wet[i].requested = true;
            }
        }
        self.previous_wet_overload = live_count > wet_capacity or wet_fade: {
            for (self.wet) |gate| if (gate.requested and gate.gain < 1) break :wet_fade true;
            break :wet_fade false;
        };
    }

    fn wetSignal(self: *Renderer, slot: usize, input: []const f32, output: []f32) bool {
        const gate = &self.wet[slot];
        if (gate.gain == 0 and !gate.requested) return false;
        const change = 200 / @as(f32, @floatFromInt(self.sample_rate)); // 5 ms wet-only
        for (input, output) |x, *y| {
            gate.gain = if (gate.requested) @min(1, gate.gain + change) else @max(0, gate.gain - change);
            y.* = if (std.math.isFinite(x)) x * gate.gain else 0;
        }
        return true;
    }

    pub const Prepared = struct {
        renderer: *Renderer,
        block: objects.Block,
    };

    /// Validate and retain the referenced sample/metadata storage until pull.
    /// Immutable configuration reads are safe while the renderer is active.
    pub fn prepare(self: *Renderer, block: objects.Block) !Prepared {
        if (block.planes.len > self.objects_lanes.len) return error.TooManyObjects;
        if (block.frames > max_frames) return error.SpatialBlockTooLarge;
        if (block.bed) |bed| {
            const expected = self.bed_layout orelse return error.UnexpectedBed;
            if (!expected.eql(&bed.layout)) return error.UnexpectedBed;
        }
        try block.validate();
        return .{ .renderer = self, .block = block };
    }

    /// first_presentation_ns is the *projected hardware presentation* of
    /// out[0]. Object metadata independently uses the block's media frames.
    /// Null deliberately selects identity instead of comparing unlike clocks.
    pub fn render(self: *Renderer, block: objects.Block, first_presentation_ns: ?u64, discontinuity: bool, out: []formats.Stereo) void {
        self.renderAt(block, pose.RenderTime.fromPrediction(first_presentation_ns), discontinuity, out);
    }

    pub fn renderAt(self: *Renderer, block: objects.Block, first_time: pose.RenderTime, discontinuity: bool, out: []formats.Stereo) void {
        std.debug.assert(block.frames == out.len and out.len <= max_frames);
        const reset_needed = discontinuity or
            (self.end_media_frame != null and self.end_media_frame.? != block.first_frame);
        if (reset_needed) self.reset();
        self.end_media_frame = block.first_frame + block.frames;
        @memset(out, .{ 0, 0 });

        var poses: [max_frames / spatial_quantum]pose.Quaternion = @splat(.identity);
        if (self.pose_provider) |provider| {
            var i: usize = 0;
            while (i < out.len) : (i += spatial_quantum) {
                const frames = @min(spatial_quantum, out.len - i);
                const midpoint = i + frames / 2;
                const delay = @as(u64, @intCast(midpoint)) * std.time.ns_per_s / self.sample_rate;
                poses[i / spatial_quantum] = self.previous_pose.nextAt(provider, first_time.advance(delay), frames, self.sample_rate).conjugate();
            }
        }

        // Claim recurring ids before assigning newcomers, so reordering planes
        // cannot steal another still-live object's filter/history.
        for (self.objects_lanes) |*lane| lane.active = false;
        for (block.planes) |plane| {
            for (self.objects_lanes) |*lane| {
                if (lane.id == plane.id) {
                    lane.active = true;
                    break;
                }
            }
        }
        var assignments: [max_scene_objects]Assignment = undefined;
        for (block.planes, assignments[0..block.planes.len]) |plane, *assignment| assignment.* = self.claim(plane.id);
        self.selectWet(block, assignments[0..block.planes.len]);
        var diffuse_samples: [max_frames]f32 = @splat(0);
        var diffuse_active = false;
        var scratch: [max_frames]f32 = undefined;
        var room_send: [spatial_quantum]f32 = undefined;
        var gated: [spatial_quantum]f32 = undefined;
        for (block.planes, assignments[0..block.planes.len]) |plane, assignment| {
            const lane = assignment.lane;
            var keys: objects.Cursor = .{};
            var offset: usize = 0;
            while (offset < out.len) : (offset += spatial_quantum) {
                const len = @min(spatial_quantum, out.len - offset);
                const aim = keys.at(plane.keys, block.first_frame + offset);
                const local = rotate(poses[offset / spatial_quantum], aim.position);
                if (assignment.fresh and offset == 0) {
                    _ = lane.fir.setDirection(directionAsHrtf(local));
                    lane.fir.reset(); // New sources start at the current pose, without a stale fade.
                    lane.early = .{ .refresh_slot = lane.early.refresh_slot };
                    lane.cue = .{};
                } else _ = lane.fir.setDirection(directionAsHrtf(local));
                for (offset..offset + len) |i| {
                    const key = keys.at(plane.keys, block.first_frame + i);
                    const driven = plane.samples[i] * key.gain;
                    scratch[i] = driven * @sqrt(1 - key.size);
                    room_send[i - offset] = scratch[i] * reflectionGain(key.room_radius);
                    if (self.object_room) |r| {
                        // Preserve the authored direct level. Vary only the early send,
                        // continuously across the metadata ramp. Unity at a wall midpoint.
                        r.diffuse(plane.id, driven * @sqrt(key.size), i);
                        continue;
                    }
                    // Size is an equal-power blend with a fixed, head-locked
                    // lateral pair, not a decoder claim about exact dispersion.
                    const spread = driven * @sqrt(key.size * 0.5);
                    diffuse_samples[i] += spread;
                    diffuse_active = diffuse_active or spread != 0;
                }
                const signal = scratch[offset..][0..len];
                const early_send = if (self.early != null or self.object_room != null)
                    self.wetSignal(lane.early.refresh_slot, room_send[0..len], gated[0..len])
                else
                    false;
                if (self.object_room) |r| {
                    if (early_send) r.early.emitAt(&lane.early, aim.position, aim.room_radius, gated[0..len], offset);
                    lane.cue.apply(local, signal);
                    lane.last_local = local;
                }
                if (self.early) |*early| if (early_send) early.emitAt(&lane.early, aim.position, aim.room_radius, gated[0..len], offset);
                if (!lane.fir.processAdd(signal, out[offset..][0..len])) unreachable;
            }
            lane.tail = lane.fir.bank.taps - 1;
            if (self.object_room != null and lane.cue.gain > 0) lane.tail += RearCue.ringout;
        }

        for (self.objects_lanes) |*lane| {
            if (lane.active or lane.id == null) continue;
            const remainder = @min(lane.tail, out.len);
            const rest = scratch[0..remainder];
            @memset(rest, 0);
            if (self.object_room != null) lane.cue.apply(lane.last_local, rest);
            if (!lane.fir.processAdd(rest, out[0..remainder])) unreachable;
            lane.tail -= remainder;
            if (lane.tail == 0) lane.id = null;
        }

        for (self.bed, 0..) |*lane, channel| {
            if (block.bed) |bed| {
                for (scratch[0..out.len], 0..) |*sample, frame| sample.* = bed.interleaved[frame * self.bed.len + channel];
            } else @memset(scratch[0..out.len], 0);
            if (lane.fir) |*fir| {
                var offset: usize = 0;
                while (offset < out.len) : (offset += spatial_quantum) {
                    const len = @min(spatial_quantum, out.len - offset);
                    const local = rotate(poses[offset / spatial_quantum], lane.direction);
                    _ = fir.setDirection(directionAsHrtf(local));
                    if (reset_needed and offset == 0) fir.reset();
                    const signal = scratch[offset..][0..len];
                    const early_send = if (self.early != null or self.object_room != null)
                        self.wetSignal(lane.early.refresh_slot, signal, gated[0..len])
                    else
                        false;
                    if (self.object_room) |r| {
                        if (early_send) r.early.emit(&lane.early, lane.direction, gated[0..len], offset);
                        lane.cue.apply(local, signal);
                    }
                    if (self.early) |*early| if (early_send) early.emit(&lane.early, lane.direction, gated[0..len], offset);
                    if (!fir.processAdd(signal, out[offset..][0..len])) unreachable;
                }
            } else if (self.lfe_policy == .equal_power) {
                const trim = 1 / @sqrt(@as(f32, 2));
                for (scratch[0..out.len], out) |bass, *frame| {
                    frame[0] += trim * bass;
                    frame[1] += trim * bass;
                }
            }
        }
        if (self.object_room) |r| {
            var pos: usize = 0;
            while (pos < out.len) : (pos += spatial_quantum) {
                const n = @min(spatial_quantum, out.len - pos);
                r.receivePosed(poses[pos / spatial_quantum], out[pos..][0..n]);
            }
        }
        const diffuse_frames = if (diffuse_active) out.len else @min(self.diffuse_tail, out.len);
        for (&self.diffuse) |*fir| if (!fir.processAdd(diffuse_samples[0..diffuse_frames], out[0..diffuse_frames])) unreachable;
        self.diffuse_tail = if (diffuse_active) self.diffuse[0].bank.taps - 1 else self.diffuse_tail - diffuse_frames;
        if (self.early) |*early| {
            var offset: usize = 0;
            while (offset < out.len) : (offset += spatial_quantum) {
                const len = @min(spatial_quantum, out.len - offset);
                early.receive(poses[offset / spatial_quantum], out[offset..][0..len]);
            }
        }
    }

    const Assignment = struct { lane: *Lane, fresh: bool };
    fn claim(self: *Renderer, id: u32) Assignment {
        var fallback: ?*Lane = null;
        for (self.objects_lanes) |*lane| {
            if (lane.id == id) return .{ .lane = lane, .fresh = false };
            if (lane.active) continue;
            if (fallback == null or lane.tail < fallback.?.tail) fallback = lane;
        }
        const lane = fallback.?; // prepare() bounded the number of simultaneous ids.
        lane.id = id;
        lane.active = true;
        lane.tail = 0;
        lane.fir.reset();
        return .{ .lane = lane, .fresh = true };
    }
};

fn directionAsHrtf(direction: objects.Direction) hrtf.Direction {
    return .{ .x = direction[0], .y = direction[1], .z = direction[2] };
}

fn rotate(rotation: pose.Quaternion, direction: objects.Direction) objects.Direction {
    const rotated = rotation.rotate(.{ direction[0], direction[1], direction[2] });
    return .{ rotated[0], rotated[1], rotated[2] };
}

test "headphone scene separates media time from projected pose time and resets id history" {
    const a = std.testing.allocator;
    const bank: hrtf.Bank = .{
        .sample_rate = 48000,
        .taps = 2,
        .directions = &.{ center, diffuse_right },
        .impulse = &.{ .{ 1, 0 }, .{ 0.25, 0 }, .{ 0, 1 }, .{ 0, 0.25 } },
    };
    var provider = try pose.HeadPoseProvider.init(.{});
    const s = @sqrt(@as(f32, 0.5));
    try std.testing.expect(provider.push(100_000_000, .{ .w = s, .x = 0, .y = 0, .z = s }));
    var renderer = try Renderer.init(a, &bank, 48000, 1, null, .mute, &provider);
    defer renderer.deinit(a);
    const keys: []const objects.Keyframe = &.{.{ .frame = 9999, .position = .{ 1, 0, 0 } }};
    const first = try renderer.prepare(.{
        .first_frame = 10000,
        .frames = 1,
        .planes = &.{.{ .id = 42, .samples = &.{1}, .keys = keys }},
    });
    var out: [1]formats.Stereo = undefined;
    renderer.render(first.block, 100_000_000, false, &out);
    try std.testing.expectEqual(formats.Stereo{ 0, 1 }, out[0]);
    renderer.render(.{ .first_frame = 10001, .frames = 1, .planes = &.{} }, 100_100_000, false, &out);
    try std.testing.expectEqual(formats.Stereo{ 0, 0.25 }, out[0]);

    renderer.render(first.block, null, true, &out);
    try std.testing.expectEqual(formats.Stereo{ 1, 0 }, out[0]);
    renderer.render(.{ .first_frame = 42, .frames = 1, .planes = &.{} }, null, false, &out);
    try std.testing.expectEqual(formats.Stereo{ 0, 0 }, out[0]);
}

test "named channel PCM can use headphones without manufacturing authored objects" {
    const a = std.testing.allocator;
    const left = nominalIn(&@as(formats.Layout, .stereo), .front_left).?;
    const right = nominalIn(&@as(formats.Layout, .stereo), .front_right).?;
    const bank: hrtf.Bank = .{
        .sample_rate = 48000,
        .taps = 1,
        .directions = &.{ directionAsHrtf(left), directionAsHrtf(right) },
        .impulse = &.{ .{ 1, 0 }, .{ 0, 1 } },
    };
    var renderer = try Renderer.init(a, &bank, 48000, 0, .stereo, .mute, null);
    defer renderer.deinit(a);
    const input = try renderer.prepare(.{
        .first_frame = 0,
        .frames = 2,
        .bed = .{ .layout = .stereo, .interleaved = &.{ 0.13, 0.9, 1, 0.3 } },
        .planes = &.{},
    });
    var out: [2]formats.Stereo = undefined;
    renderer.render(input.block, null, true, &out);
    try std.testing.expectEqual(formats.Stereo{ 0.13, 0.9 }, out[0]);
    try std.testing.expectEqual(formats.Stereo{ 1, 0.3 }, out[1]);
}

fn reflectionGain(radius: f32) f32 {
    return 0.5 + 0.5 * @min(radius, 1.5);
}

test "JOC radius survives direction interpolation and only scales the early return" {
    const keys = [_]objects.Keyframe{
        .{ .frame = 0, .position = .{ 0.25, 0, 0 }, .room_radius = 0.25 },
        .{ .frame = 100, .position = .{ 1, 0, 0 }, .room_radius = 1 },
    };
    var cursor: objects.Cursor = .{};
    const middle = cursor.at(&keys, 50);
    try std.testing.expectEqual(@as(f32, 0.625), middle.room_radius);
    try std.testing.expectEqual(@as(f32, 1), middle.gain);
    try std.testing.expectEqual(@as(f32, 0.8125), reflectionGain(middle.room_radius));
    try std.testing.expectEqual(@as(f32, 1), reflectionGain(1));
    try std.testing.expectEqual(@as(f32, 1.25), reflectionGain(2));
}
