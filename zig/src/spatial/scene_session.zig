const std = @import("std");
const RenderTime = @import("head_pose.zig").RenderTime;
const graph = @import("../graph/graph.zig");
const signal = @import("../decode/block.zig");
const SceneQueue = @import("../decode/scene_queue.zig").SceneQueue;
const playback = @import("track_graph.zig");
const presentation = @import("presentation.zig");
const hrtf = @import("hrtf.zig");
const pose = @import("head_pose.zig");
const post_rate = @import("post_rate.zig");

pub const HeadphoneIntent = enum { world_locked, head_locked, direct_stereo };

pub const Sizing = struct {
    slots: usize = 4,
    frames: usize = 8192,
    keys: usize = 256,

    // Small TrueHD AUs need enough queue slots for a device callback of
    // several hundred frames. Bound bytes separately from slot count.
    pub const truehd: Sizing = .{ .slots = 64, .frames = 160, .keys = 160 };
};

pub const Config = struct {
    sample_rate: u32,
    layout: graph.Layout,
    bank: ?*const hrtf.Bank = null,
    room_strength: ?*const @import("room_tail.zig").Strength = null,
    pose_provider: ?*const pose.HeadPoseProvider = null,
    // The installed bank's provenance is independent of its in-memory layout.
    allow_builtin_derived_hrir: bool = true,
};

/// A scene slot is worker-owned, but its Lane and render graphs belong to the
/// callback until the Session acknowledges promotion or the device stops.
pub const Slot = struct {
    queue: SceneQueue,
    speakers: *playback.Track,
    headphones: ?*playback.Track,
    headphone_bank: ?*hrtf.Bank = null,
    speaker_bridge: ?post_rate.Bridge = null,
    headphone_bridge: ?post_rate.Bridge = null,
    dry_to_wet: ?@import("../output/sink.zig").Mapper = null,
    wet_to_dry: ?@import("../output/sink.zig").Mapper = null,
    lane: presentation.Lane,
    desired_start: u64 = 0,
    fade_frames: usize = 0,
    // Optional device-rate timestamp on the lead track's media clock;
    // rebasing an output callback never changes this trigger.
    fade_media_frame: ?u64 = null,
    ordinary_program: bool = false,
    published: bool = false,
    duration_ms: u64 = 0,
    transition_id: u64 = 0,
    // Queue moves are serialized with render. Other fields are immutable
    // after publication and belong to this slot, not the next prefetch.
    queue_index: i32 = -1,

    pub fn create(a: std.mem.Allocator, config: Config, format: signal.Format, source_rate: u32, generation: u64, intent: HeadphoneIntent, sizing: Sizing) !*Slot {
        const self = try a.create(Slot);
        errdefer a.destroy(self);
        var queue = try SceneQueue.init(a, sizing.slots, .{
            .format = format,
            .sample_rate = source_rate,
            .max_frames = sizing.frames,
            .max_keys_per_object = sizing.keys,
        });
        errdefer queue.deinit(a);
        const speakers = try playback.Track.create(a, source_rate, format, .{ .speakers = .{ .layout = config.layout } });
        errdefer speakers.destroy();
        const adapted_bank = if (config.bank) |bank| adapted: {
            if (intent == .direct_stereo or bank.sample_rate == source_rate) break :adapted null;
            const converted = try a.create(hrtf.Bank);
            errdefer a.destroy(converted);
            converted.* = post_rate.convertBankWithPolicy(a, bank, source_rate, config.allow_builtin_derived_hrir) catch |err| switch (err) {
                error.UnsupportedExplicitHrirRate => {
                    a.destroy(converted);
                    break :adapted null;
                },
                else => return err,
            };
            break :adapted converted;
        } else null;
        errdefer if (adapted_bank) |bank| {
            bank.deinit(a);
            a.destroy(bank);
        };
        const headphones = if (intent == .direct_stereo)
            try playback.Track.create(a, source_rate, format, .{ .speakers = .{ .layout = .stereo } })
        else if (config.bank) |bank| headphones: {
            // An unsupported explicit grid stays configured for other tracks,
            // but this lane is dry rather than substituting another HRTF.
            const selected = adapted_bank orelse if (bank.sample_rate == source_rate) bank else break :headphones null;
            break :headphones playback.Track.create(a, source_rate, format, .{ .headphones = .{
                .bank = selected,
                .room_strength = config.room_strength,
                .provider = if (intent == .head_locked) null else config.pose_provider,
                .allow_builtin_derived_hrir = config.allow_builtin_derived_hrir,
            } }) catch |err| switch (err) {
                error.UnsupportedOrder, error.InsufficientHrirCoverage, error.HrirSampleRateMismatch, error.UnsupportedHrirLength => null,
                else => return err,
            };
        } else null;
        errdefer if (headphones) |renderer| renderer.destroy();
        var speaker_bridge = if (source_rate != config.sample_rate)
            try post_rate.Bridge.init(a, source_rate, config.sample_rate, speakers.layout.channels())
        else
            null;
        errdefer if (speaker_bridge) |*bridge| bridge.deinit(a);
        const headphone_bridge = if (source_rate != config.sample_rate and headphones != null and speakers.layout.channels() != 2)
            try post_rate.Bridge.init(a, source_rate, config.sample_rate, 2)
        else
            null;
        const Mapper = @import("../output/sink.zig").Mapper;
        const stereo: graph.Layout = .stereo;
        self.* = .{
            .dry_to_wet = if (headphone_bridge != null) Mapper.init(speakers.layout, stereo, .fold_to_stereo) catch null else null,
            .wet_to_dry = if (headphone_bridge != null) Mapper.init(stereo, speakers.layout, .direct) catch null else null,
            .queue = queue,
            .speakers = speakers,
            .headphones = headphones,
            .headphone_bank = adapted_bank,
            .headphone_bridge = headphone_bridge,
            .lane = .{ .queue = &self.queue, .track = speakers, .accepted_generation = generation, .bridge = speaker_bridge },
        };
        return self;
    }

    pub fn destroy(self: *Slot, a: std.mem.Allocator) void {
        self.lane.release();
        if (self.lane.bridge) |*bridge| bridge.deinit(a);
        if (self.speaker_bridge) |*bridge| bridge.deinit(a);
        if (self.headphone_bridge) |*bridge| bridge.deinit(a);
        if (self.headphones) |phones| phones.destroy();
        self.speakers.destroy();
        if (self.headphone_bank) |bank| {
            bank.deinit(a);
            a.destroy(bank);
        }
        self.queue.deinit(a);
        a.destroy(self);
    }

    /// Pull a single edge for the playback graph. No silence padding: the
    /// consumer must distinguish starvation from EOF before scheduling a mix.
    pub fn pullEdge(self: *Slot, context: graph.CompileContext, mix: graph.Mix, first: u64, out: []f32) !usize {
        return self.pullEdgeAt(context, mix, first, null, out);
    }

    pub fn pullEdgeAt(self: *Slot, context: graph.CompileContext, mix: graph.Mix, first: u64, time: ?u64, out: []f32) !usize {
        return self.pullEdgeWithTime(context, mix, first, RenderTime.fromPrediction(time), out);
    }

    pub fn pullEdgeWithTime(self: *Slot, context: graph.CompileContext, mix: graph.Mix, first: u64, time: RenderTime, out: []f32) !usize {
        const route = context.route(self.queue.limits.format, mix);
        self.choose(route == .binaural);
        if (self.lane.outputRate() != context.output_format.sample_rate or
            !self.lane.track.layout.eql(&context.output_format.layout)) return error.InvalidTrackRoute;
        const channels = context.output_format.layout.channels();
        const frames = @min(graph.block_frames, out.len / channels, try self.lane.prepareOutputAt(first, time));
        if (frames == 0) return 0;
        _ = try self.lane.pullAt(frames, first, time, out[0 .. frames * channels]);
        return frames * channels;
    }

    fn choose(self: *Slot, headphones: bool) void {
        const track = if (headphones) self.headphones orelse self.speakers else self.speakers;
        if (track == self.lane.track) return;
        // An equal-channel route transition keeps the SRC's queued samples,
        // phase and history; only newly fed source frames use the new renderer.
        if (track.layout.channels() == self.lane.track.layout.channels()) {
            self.lane.track = track;
            track.reset();
            return;
        }
        const from_speakers = self.lane.track == self.speakers;
        if (from_speakers) self.speaker_bridge = self.lane.bridge else self.headphone_bridge = self.lane.bridge;
        const previous_bridge = if (from_speakers) &self.speaker_bridge else &self.headphone_bridge;
        self.lane.track = track;
        self.lane.bridge = if (track == self.speakers) value: {
            const previous = self.speaker_bridge;
            self.speaker_bridge = null;
            break :value previous;
        } else value: {
            const previous = self.headphone_bridge;
            self.headphone_bridge = null;
            break :value previous;
        };
        if (self.lane.bridge) |*bridge| {
            if (previous_bridge.*) |*old| {
                const map = if (from_speakers) &self.dry_to_wet else &self.wet_to_dry;
                bridge.inherit(old, if (map.*) |*value| value else null);
            }
        }
        self.lane.track.reset();
    }
};

pub const Session = struct {
    edge_pcm: [graph.block_frames * @import("../graph/format.zig").max_channels]f32 = undefined,
    edge_frame: u64 = 0,
    allocator: std.mem.Allocator,
    config: Config,
    primary: *Slot,
    prepared: ?*Slot = null,
    pending: std.atomic.Value(?*Slot) = .init(null),
    promoted: std.atomic.Value(?*Slot) = .init(null),
    rejected: std.atomic.Value(?*Slot) = .init(null),
    withdraw: std.atomic.Value(bool) = .init(false),
    withdrawal_completed: std.atomic.Value(bool) = .init(false),
    overlap_active: std.atomic.Value(bool) = .init(false),
    pair: presentation.Pair,
    consumer_primary: *Slot,
    consumer_follow: ?*Slot = null,

    pub fn create(a: std.mem.Allocator, config: Config, format: signal.Format, source_rate: u32, generation: u64, intent: HeadphoneIntent, sizing: Sizing) !*Session {
        const self = try a.create(Session);
        errdefer a.destroy(self);
        const primary = try Slot.create(a, config, format, source_rate, generation, intent, sizing);
        self.* = .{
            .allocator = a,
            .config = config,
            .primary = primary,
            .consumer_primary = primary,
            .pair = .{ .lead = &primary.lane },
        };
        return self;
    }

    /// Only after callback quiesces.
    pub fn destroy(self: *Session) void {
        self.primary.destroy(self.allocator);
        if (self.prepared) |slot| slot.destroy(self.allocator);
        self.allocator.destroy(self);
    }

    /// Producer creates/fills the next slot exclusively before publishing.
    pub fn prepare(self: *Session, format: signal.Format, source_rate: u32, generation: u64, desired_start: u64, fade_frames: usize, intent: HeadphoneIntent, sizing: Sizing) !*Slot {
        if (self.prepared != null) return error.AlreadyPrepared;
        const slot = try Slot.create(self.allocator, self.config, format, source_rate, generation, intent, sizing);
        slot.desired_start = desired_start;
        slot.fade_frames = fade_frames;
        self.prepared = slot;
        return slot;
    }

    pub fn publish(self: *Session) void {
        const slot = self.prepared orelse return;
        slot.published = true;
        self.pending.store(slot, .release);
    }

    /// Producer retires only after the callback's last access to old Slot.
    pub fn collect(self: *Session) bool {
        const acknowledged = self.promoted.swap(null, .acq_rel) orelse return false;
        const retired = self.primary;
        self.primary = acknowledged;
        self.prepared = null;
        retired.destroy(self.allocator);
        return true;
    }

    /// Worker calls only with a quiesced callback and after collecting an
    /// already-completed handoff. A cancelled slot is never reclaimed while
    /// a callback might still own one of its leases.
    pub fn cancelPrepared(self: *Session) void {
        const slot = self.prepared orelse return;
        self.pending.store(null, .release);
        self.withdraw.store(false, .release);
        self.rejected.store(null, .release);
        self.withdrawal_completed.store(false, .release);
        self.consumer_follow = null;
        self.pair.reject();
        self.publishTransitionActive();
        self.prepared = null;
        slot.destroy(self.allocator);
    }

    pub fn overlapActive(self: *const Session) bool {
        return self.overlap_active.load(.acquire);
    }

    fn publishTransitionActive(self: *Session) void {
        self.overlap_active.store(self.pair.transitionActive(), .release);
    }

    /// Control worker only, after callback quiesces. Keep the same Slot
    /// address, including pending decoded audio and remote worker queue.
    pub fn splitPreparedForProgram(self: *Session) !?*Session {
        if (self.pair.transitionActive() or self.promoted.load(.acquire) != null or self.rejected.load(.acquire) != null)
            return error.SceneOverlapInProgress;
        const slot = self.prepared orelse return null;
        const successor = try self.allocator.create(Session);
        successor.* = .{
            .allocator = self.allocator,
            .config = self.config,
            .primary = slot,
            .consumer_primary = slot,
            .pair = .{ .lead = &slot.lane },
        };
        self.pending.store(null, .release);
        self.prepared = null;
        self.consumer_follow = null;
        self.pair.following = null;
        self.pair.fade = null;
        slot.published = false;
        return successor;
    }

    // Also called while paused: withdrawal must not wait for audio to advance.
    pub fn activatePending(self: *Session) bool {
        if (self.pending.swap(null, .acq_rel)) |slot| self.consumer_follow = slot;
        if (!self.withdraw.swap(false, .acq_rel)) return false;
        const slot = self.consumer_follow orelse return false;
        self.pair.reject();
        self.consumer_follow = null;
        self.publishTransitionActive();
        self.withdrawal_completed.store(true, .release);
        self.rejected.store(slot, .release);
        return true;
    }

    pub fn render(self: *Session, output: []f32, graph_frame: u64, presentation_ns: ?u64, request_headphones: bool) !presentation.Output {
        return self.renderAt(output, graph_frame, RenderTime.fromPrediction(presentation_ns), request_headphones);
    }

    pub fn renderAt(self: *Session, output: []f32, graph_frame: u64, time: RenderTime, request_headphones: bool) !presentation.Output {
        const headphones = self.useHeadphones(request_headphones);
        self.consumer_primary.choose(headphones);
        if (self.consumer_follow) |slot| {
            slot.choose(headphones);
            if (self.pair.following == null) {
                try self.pair.prepare(&slot.lane, slot.desired_start, slot.fade_frames);
                if (slot.fade_media_frame) |frame| self.pair.setFadeMediaStart(.{
                    .generation = self.consumer_primary.lane.accepted_generation,
                    .frame = frame,
                    .sample_rate = self.config.sample_rate,
                });
            }
        }
        errdefer self.publishTransitionActive();
        const result = try self.pair.pullAt(output, graph_frame, time);
        self.publishTransitionActive();
        if (result.promoted) {
            const next = self.consumer_follow.?;
            self.consumer_primary = next;
            self.consumer_follow = null;
            self.promoted.store(next, .release);
        } else if (result.rejected) {
            const rejected = self.consumer_follow.?;
            self.consumer_follow = null;
            self.rejected.store(rejected, .release);
        }
        return result;
    }

    pub fn useHeadphones(self: *Session, requested: bool) bool {
        return requested and self.consumer_primary.headphones != null and
            (if (self.consumer_follow) |slot| slot.headphones != null else true);
    }
};

test "moving 44.1 kHz object is rendered in native media time before 48 kHz playback conversion" {
    const a = std.testing.allocator;
    const native = 44100;
    const device = 48000;
    const session = try Session.create(a, .{
        .sample_rate = device,
        .layout = .stereo,
    }, .{ .objects = .{ .maximum_objects = 1 } }, native, 4, .world_locked, .{});
    defer session.destroy();
    const positions = @import("objects.zig");
    const frames = 441;
    const origin: u64 = 882;
    const keys: []const positions.Keyframe = &.{
        .{ .frame = origin, .position = .{ 1, 0.6, 0 } },
        .{ .frame = origin + 220, .position = .{ 1, -0.6, 0 } },
    };
    const impulse: [frames]f32 = @splat(0.75);
    try session.primary.queue.tryPushTagged(4, .{
        .sample_rate = native,
        .first_media_frame = origin,
        .frames = frames,
        .payload = .{ .objects = .{
            .first_frame = origin,
            .frames = frames,
            .planes = &.{.{ .id = 32, .samples = &impulse, .keys = keys }},
        } },
    });
    session.primary.lane.producer_finished.store(true, .release);
    var output: [480 * 2]f32 = undefined;
    const result = try session.render(&output, 100, null, false);
    try std.testing.expect(!result.missing);
    try std.testing.expectEqual(@as(usize, 479), result.point_offset);
    try std.testing.expectEqual(presentation.MediaPoint{ .generation = 4, .frame = origin + 440, .sample_rate = native }, result.point.?);
    try std.testing.expect(output[48 * 2] > 2 * output[48 * 2 + 1]);
    try std.testing.expect(output[300 * 2 + 1] > 2 * @abs(output[300 * 2]));
    try std.testing.expect(session.primary.lane.finished());
}

test "room return follows object and Ambisonic tracks, not speaker or direct stereo routes" {
    const a = std.testing.allocator;
    var control: @import("room_tail.zig").Strength = .{};
    control.set(1);
    var bank = try hrtf.Bank.analytic(48000);
    defer bank.deinit(a);
    const config: Config = .{ .sample_rate = 48000, .layout = .stereo, .bank = &bank, .room_strength = &control };
    const frames = 1536;
    const formats = [_]signal.Format{ .{ .objects = .{ .maximum_objects = 1 } }, .{ .ambisonics = .{ .order = 0 } } };
    for (formats) |format| {
        const session = try Session.create(a, config, format, 48000, 1, .world_locked, .{});
        defer session.destroy();
        try std.testing.expect(session.primary.speakers.room_tail == null);
        var impulse: [frames]f32 = @splat(0);
        impulse[0] = 1;
        const keys: []const @import("objects.zig").Keyframe = &.{.{ .frame = 0, .position = .{ 1, 0, 0 } }};
        var source: signal.Block = .{
            .sample_rate = 48000,
            .first_media_frame = 0,
            .frames = frames,
            .payload = switch (format) {
                .objects => .{ .objects = .{
                    .first_frame = 0,
                    .frames = frames,
                    .planes = &.{.{ .id = 7, .samples = &impulse, .keys = keys }},
                } },
                .ambisonics => |hoa| .{ .ambisonics = .{ .format = hoa, .planes = &.{&impulse} } },
                else => unreachable,
            },
        };
        try session.primary.queue.tryPushTagged(1, source);
        var pcm: [frames * 2]f32 = undefined;
        const result = try session.render(&pcm, 0, null, true);
        try std.testing.expect(!result.missing);
        try std.testing.expectEqual(frames - 1, result.point.?.frame);
        var energy: f32 = 0;
        for (pcm[1200..]) |sample| energy += sample * sample;
        try std.testing.expect(energy > 1e-8);
        impulse[0] = 0;
        source.discontinuity = true;
        try session.primary.queue.tryPushTagged(1, source);
        _ = try session.render(&pcm, frames, null, true);
        for (pcm) |sample| try std.testing.expectEqual(0, sample);
    }
    const direct = try Slot.create(a, config, .{ .pcm = .stereo }, 48000, 1, .direct_stereo, .{});
    defer direct.destroy(a);
    try std.testing.expect(direct.headphones.?.room_tail == null);
}

test "scene switching retains fractional rate phase and every input frame" {
    const a = std.testing.allocator;
    var bank = try hrtf.Bank.analytic(48000);
    defer bank.deinit(a);
    const format: signal.Format = .{ .objects = .{ .maximum_objects = 1 } };
    for ([_]bool{ false, true }) |toggle| {
        const s = try Session.create(a, .{ .sample_rate = 48000, .layout = .stereo, .bank = &bank }, format, 44100, 1, .world_locked, .{});
        defer s.destroy();
        const pcm: [4410]f32 = @splat(0.05);
        try s.primary.queue.tryPushTagged(1, .{ .sample_rate = 44100, .first_media_frame = 0, .frames = pcm.len, .payload = .{ .objects = .{ .first_frame = 0, .frames = pcm.len, .planes = &.{.{
            .id = 1,
            .samples = &pcm,
            .keys = &.{.{ .frame = 0, .position = .{ 1, 0, 0 } }},
        }} } } });
        s.primary.lane.producer_finished.store(true, .release);
        var out: [256]f32 = undefined;
        var total: usize = 0;
        for (0..50) |block| {
            const result = try s.render(&out, block * 128, null, toggle and block % 2 == 1);
            if (result.point) |p| {
                if (block == 1) try std.testing.expectEqual(@as(u64, 234), p.frame);
                total += result.point_offset + 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 4800), total);
    }
}

test "scene follower slots trigger refill even as primary still owns its block" {
    const a = std.testing.allocator;
    const format: signal.Format = .{ .pcm = .stereo };
    const s = try Session.create(a, .{ .sample_rate = 48000, .layout = .stereo }, format, 48000, 1, .world_locked, .{});
    defer s.destroy();
    const n = try s.prepare(format, 48000, 2, 0, 1536, .world_locked, .{});
    const pcm: [3072]f32 = @splat(0.5);
    try s.primary.queue.tryPushTagged(1, .{ .sample_rate = 48000, .first_media_frame = 0, .frames = 1536, .payload = .{ .pcm = .{ .layout = .stereo, .interleaved = &pcm } } });
    for (0..4) |i| try n.queue.tryPushTagged(2, .{ .sample_rate = 48000, .first_media_frame = 128 * i, .frames = 128, .payload = .{ .pcm = .{ .layout = .stereo, .interleaved = pcm[0..256] } } });
    s.publish();
    _ = s.activatePending();
    var out: [256]f32 = undefined;
    for (0..4) |i| {
        const result = try s.render(&out, 128 * i, null, false);
        try std.testing.expect(result.released);
        try std.testing.expectEqual(@as(usize, 1), s.primary.queue.available());
    }
    const starved = try s.render(&out, 512, null, false);
    try std.testing.expect(starved.follow_starved);
    try std.testing.expectApproxEqAbs(@import("../nodes/dsp.zig").crossfade(0.5, 0, 1.0 / 3.0), out[0], 0.00001);
}

test "closed empty follower is rejected rather than reporting buffering indefinitely" {
    const a = std.testing.allocator;
    const format: signal.Format = .{ .pcm = .stereo };
    const s = try Session.create(a, .{ .sample_rate = 48000, .layout = .stereo }, format, 48000, 1, .world_locked, .{});
    defer s.destroy();
    const n = try s.prepare(format, 48000, 2, 0, 1536, .world_locked, .{});
    s.primary.lane.producer_finished.store(true, .release);
    n.lane.producer_finished.store(true, .release);
    s.publish();
    _ = s.activatePending();
    var out: [256]f32 = undefined;
    const end = try s.render(&out, 0, null, false);
    try std.testing.expect(!end.missing and end.rejected and !end.promoted);
    try std.testing.expectEqual(n, s.rejected.load(.acquire).?);
    try std.testing.expect(!(try s.render(&out, 128, null, false)).missing);
}

test "withdrawal retires the follower at a paused callback boundary without promoting" {
    const a = std.testing.allocator;
    const format: signal.Format = .{ .pcm = .stereo };
    const s = try Session.create(a, .{ .sample_rate = 48000, .layout = .stereo }, format, 48000, 1, .world_locked, .{});
    defer s.destroy();
    const n = try s.prepare(format, 48000, 2, 0, 0, .world_locked, .{});
    s.publish();
    s.withdraw.store(true, .release);
    try std.testing.expect(s.activatePending());
    try std.testing.expectEqual(n, s.rejected.load(.acquire).?);
    try std.testing.expect(s.consumer_follow == null and s.pair.following == null);
}

test "an object edge selects dry stereo for separation and the device policy for playback" {
    const a = std.testing.allocator;
    var bank = try hrtf.Bank.analytic(48000);
    defer bank.deinit(a);
    const slot = try Slot.create(a, .{ .sample_rate = 48000, .layout = .stereo, .bank = &bank }, .{ .objects = .{ .maximum_objects = 1 } }, 48000, 1, .world_locked, .{});
    defer slot.destroy(a);
    const samples: [96]f32 = @splat(0.25);
    const keys = [_]@import("objects.zig").Keyframe{.{ .frame = 0, .position = .{ 1, 0, 0 } }};
    try slot.queue.tryPushTagged(1, .{
        .sample_rate = 48000,
        .first_media_frame = 0,
        .frames = samples.len,
        .payload = .{ .objects = .{ .first_frame = 0, .frames = samples.len, .planes = &.{.{ .id = 1, .samples = &samples, .keys = &keys }} } },
    });
    var context: graph.CompileContext = .{ .output_format = .{ .sample_rate = 48000 }, .spatial_enabled = true };
    var dry: [64]f32 = undefined;
    var out: [64]f32 = undefined;
    try std.testing.expectEqual(dry.len, try slot.pullEdge(context, .neutral, 0, &dry));
    try std.testing.expect(slot.lane.track == slot.speakers and dry[0] > 0);
    try std.testing.expectEqual(out.len, try slot.pullEdge(context, .presentation, 32, &out));
    try std.testing.expect(slot.lane.track == slot.headphones.?);
    context.spatial_enabled = false;
    try std.testing.expectEqual(out.len, try slot.pullEdge(context, .presentation, 64, &out));
    try std.testing.expectEqualSlices(f32, &dry, &out);
}
