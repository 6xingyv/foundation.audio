const std = @import("std");
const graph = @import("../graph/graph.zig");
const decoded = @import("../decode/block.zig");
const Track = @import("../spatial/track_graph.zig").Track;
const Bank = @import("../spatial/hrtf.zig").Bank;
const HeadPoseProvider = @import("../spatial/head_pose.zig").HeadPoseProvider;
const RenderTime = @import("../spatial/head_pose.zig").RenderTime;
const Strength = @import("../spatial/room_tail.zig").Strength;
const PeakGuard = @import("../spatial/peak_guard.zig").PeakGuard;

pub const control_port = 8;
const identity_mask: u64 = (1 << 21) - 1;
pub const max_identity: u32 = 1 << 21;

pub const Successors = struct {
    preparing: u32 = 0,
    committed: u32 = 0,

    pub fn encode(self: Successors) u64 {
        return @as(u64, self.preparing) | (@as(u64, self.committed) << 32);
    }

    pub fn decode(raw: u64) Successors {
        return .{ .preparing = @truncate(raw), .committed = @intCast(raw >> 32) };
    }

    pub fn accepts(self: Successors, identity: u32) bool {
        return identity == 0 or identity == self.preparing or identity == self.committed;
    }
};

pub fn laneIdentity(token: f32) u32 {
    const exact: u32 = @intFromFloat(@abs(token));
    return exact & ~guard_bit;
}

/// Dezipper at the actual output stage: queued/reconstructed incoming
/// samples are removed at once; decay only the last output discontinuity,
/// not more of the withdrawn track or the outgoing graph's history.
pub const Recovery = struct {
    const channels = @import("../graph/format.zig").max_channels;
    identity: u32 = 0,
    previous: [channels]f32 = @splat(0),
    held: [channels]f32 = @splat(0),
    remaining: u32 = 0,
    span: u32 = 1,

    pub fn apply(self: *Recovery, output: []f32, rate: u32, accepted: Successors, active: u32) void {
        if (active == 0 and self.identity == 0 and self.remaining == 0) return;
        if (!accepted.accepts(self.identity)) {
            self.span = @max(1, rate / 200);
            self.remaining = self.span;
            self.held = self.previous;
        }
        self.identity = active;
        if (self.remaining != 0) {
            const t = @as(f32, @floatFromInt(self.remaining)) / @as(f32, @floatFromInt(self.span));
            // A convex ramp cannot create a peak above either input.
            // The held value is a single sample, never the removed signal.
            const weight = t * t;
            for (output, self.held[0..output.len]) |*sample, held|
                sample.* = sample.* * (1 - weight) + held * weight;
            self.remaining -= 1;
        }
        @memcpy(self.previous[0..output.len], output);
    }
};
const guard_bit: u32 = 1 << 22;

// Delay-aligned, exact-in-f32 control. Positive is dry ordinary PCM;
// negative is the authored edge's selected presentation (native or explicit
// neutral). Authored PCM is never fed through another HRTF.
pub fn laneToken(generation: u64, preserve: bool, guard: bool) f32 {
    const identity: u32 = @intCast((generation & identity_mask) + 1);
    if (preserve) return -@as(f32, @floatFromInt(identity | (if (guard) guard_bit else 0)));
    return @floatFromInt(identity);
}

fn needsGuard(values: graph.Stereo) bool {
    for (values) |value| {
        if (value > 0 or value < -@as(f32, @floatFromInt(guard_bit))) return true;
    }
    return false;
}

const Entry = struct {
    track: *Track,
    tag: f32 = 0,
    end: ?u64 = null,
};

// The selected installed bank and all nested graphs outlive both render lanes.
// No allocation or construction is allowed after handing them to the callback.
pub const State = struct {
    lanes: [2]Entry,
    wide: ?*Track = null,
    wide_end: ?u64 = null,
    trailing_lead: f32 = 0,
    guard: PeakGuard,

    pub fn init(a: std.mem.Allocator, layout: graph.Layout, rate: u32, bank: *const Bank, provider: ?*const HeadPoseProvider, room_strength: ?*const Strength) !State {
        const route: @import("../spatial/track_graph.zig").Route = .{ .headphones = .{
            .bank = bank,
            .provider = provider,
            .room_strength = room_strength,
            .drain_ordinary_effect = true,
        } };
        const ordinary: decoded.Format = .{ .pcm = .stereo };
        const first = try Track.create(a, rate, ordinary, route);
        errdefer first.destroy();
        const second = try Track.create(a, rate, ordinary, route);
        errdefer second.destroy();
        return .{
            .lanes = .{ .{ .track = first }, .{ .track = second } },
            .wide = if (layout.eql(&@as(graph.Layout, .stereo))) null else try Track.create(a, rate, .{ .channel_bed = layout }, route),
            .guard = PeakGuard.init(rate),
        };
    }

    pub fn deinit(self: *State, _: std.mem.Allocator) void {
        if (self.wide) |track| track.destroy();
        for (&self.lanes) |*entry| entry.track.destroy();
    }

    pub fn reset(self: *State) void {
        for (&self.lanes) |*entry| {
            entry.tag = 0;
            entry.end = null;
            entry.track.reset();
        }
        if (self.wide) |track| track.reset();
        self.wide_end = null;
        self.trailing_lead = 0;
        self.guard.reset();
    }

    const Stereo = graph.Stereo;

    fn assign(self: *State, tags: Stereo) [2]?usize {
        var slots: [2]?usize = .{ null, null };
        var occupied: [2]bool = .{ false, false };
        // Reserve both old identities before replacing either. On promotion,
        // the incoming track's exact same graph becomes the outgoing lane.
        for (tags, 0..) |tag, lane| {
            if (tag <= 0) continue;
            for (&self.lanes, 0..) |*entry, i| {
                if (entry.tag != tag or occupied[i]) continue;
                slots[lane] = i;
                occupied[i] = true;
                break;
            }
        }
        for (tags, 0..) |tag, lane| {
            if (tag <= 0 or slots[lane] != null) continue;
            const i: usize = if (occupied[0]) 1 else 0;
            slots[lane] = i;
            occupied[i] = true;
            self.lanes[i].tag = tag;
            self.lanes[i].end = null;
        }
        return slots;
    }

    pub fn render(self: *State, first: u64, time: ?u64, controls: []const Stereo, lead: []const Stereo, next: []const Stereo, lead_output: []Stereo, next_output: []Stereo) void {
        self.renderLanes(first, RenderTime.fromPrediction(time), false, controls, lead, next, lead_output, next_output);
    }

    fn renderLanes(self: *State, first: u64, time: RenderTime, paused: bool, controls: []const Stereo, lead: []const Stereo, next: []const Stereo, lead_output: []Stereo, next_output: []Stereo) void {
        @memcpy(lead_output, lead);
        @memcpy(next_output, next);
        const rate = self.lanes[0].track.rate;
        var start: usize = 0;
        while (start < controls.len) {
            const tags = controls[start];
            var end = start + 1;
            while (end < controls.len and controls[end][0] == tags[0] and controls[end][1] == tags[1]) : (end += 1) {}
            const slots = self.assign(tags);
            const stamp = time.advance(@as(u64, start) * std.time.ns_per_s / rate);
            if (tags[0] != 0) self.trailing_lead = @max(0, tags[0]);
            if (!paused and tags[0] == 0 and tags[1] == 0 and self.trailing_lead != 0) {
                // A Program underflow/EOF can expose already ringing
                // virtual-speaker FIR/room output. Drain only into actual
                // empty output, never on top of the next track or as media.
                for (&self.lanes) |*entry| {
                    if (entry.tag != self.trailing_lead or entry.end != first + start) continue;
                    const filled = entry.track.renderTailAt(first + start, stamp, interleavedMut(lead_output[start..end]));
                    @memset(lead_output[start + filled .. end], .{ 0, 0 });
                    entry.end = first + start + filled;
                    if (entry.track.tailFrames() == 0) self.trailing_lead = 0;
                    break;
                }
            }
            for (slots, [2][]const Stereo{ lead, next }, [2][]Stereo{ lead_output, next_output }) |slot, input, output| {
                if (slot) |i| {
                    const entry = &self.lanes[i];
                    const frame = first + start;
                    renderTrack(entry.track, frame, stamp, entry.end != frame, interleaved(input[start..end]), interleavedMut(output[start..end]));
                    entry.end = first + end;
                }
            }
            start = end;
        }
    }

    /// Only the prior lead on the selected Program headphone route can
    /// drain into the next otherwise-empty buffer.
    pub fn hasContinuousTail(self: *const State, next_frame: u64) bool {
        if (self.trailing_lead == 0) return false;
        for (&self.lanes) |*entry| {
            if (entry.tag == self.trailing_lead and entry.end == next_frame)
                return entry.track.tailFrames() != 0;
        }
        return false;
    }

    pub fn protect(self: *State, buffers: []Stereo, controls: []const Stereo) void {
        var start: usize = 0;
        while (start < controls.len) {
            const guarding = needsGuard(controls[start]) or (controls[start][0] == 0 and controls[start][1] == 0);
            var end = start + 1;
            while (end < controls.len and (needsGuard(controls[end]) or (controls[end][0] == 0 and controls[end][1] == 0)) == guarding) : (end += 1) {}
            if (guarding) self.guard.process(buffers[start..end]) else self.guard.reset();
            start = end;
        }
    }

    pub fn renderWide(self: *State, first: u64, time: ?u64, input: []const f32, output: []f32) void {
        self.renderWideAt(first, RenderTime.fromPrediction(time), input, output);
    }

    pub fn renderWideAt(self: *State, first: u64, time: RenderTime, input: []const f32, output: []f32) void {
        const track = self.wide orelse unreachable;
        renderTrack(track, first, time, self.wide_end != first, input, output);
        self.wide_end = first + output.len / 2;
        self.guard.processPcm(output, 2);
    }

    fn renderTrack(track: *Track, first: u64, time: RenderTime, discontinuity: bool, input: []const f32, output: []f32) void {
        track.renderAt(.{
            .sample_rate = track.rate,
            .first_media_frame = first,
            .frames = output.len / 2,
            .discontinuity = discontinuity,
            .payload = .{ .pcm = .{ .layout = switch (track.format) {
                .pcm, .channel_bed => |layout| layout,
                else => unreachable,
            }, .interleaved = input } },
        }, 0, output.len / 2, first, time, output) catch unreachable;
    }

    fn interleaved(samples: []const Stereo) []const f32 {
        return std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(samples));
    }

    fn interleavedMut(samples: []Stereo) []f32 {
        return std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(samples));
    }
};

pub const Context = struct {
    state: ?*State = null,
    presentation_ns: ?u64 = null,
    time: ?RenderTime = null,
    paused: bool = false,
    successors: ?Successors = null,
    recovery: ?*Recovery = null,

    pub fn accepts(self: *const Context, tag: f32) bool {
        return if (self.successors) |accepted| accepted.accepts(laneIdentity(tag)) else true;
    }

    pub fn dezip(self: *const Context, sample: *graph.Stereo, rate: u32, incoming: u32) void {
        if (self.recovery) |state| state.apply(sample[0..], rate, self.successors.?, incoming);
    }

    pub fn render(self: *const Context, b: graph.Block, controls: []const graph.Stereo, lead: []const graph.Stereo, next: []const graph.Stereo, lead_output: []graph.Stereo, next_output: []graph.Stereo) void {
        const state = self.state orelse unreachable;
        if (b.discontinuity) state.reset();
        state.renderLanes(b.first_frame, self.time orelse RenderTime.fromPrediction(self.presentation_ns), self.paused, controls, lead, next, lead_output, next_output);
    }
};
