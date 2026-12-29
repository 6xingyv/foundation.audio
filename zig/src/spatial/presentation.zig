const std = @import("std");
const RenderTime = @import("head_pose.zig").RenderTime;
const decoded = @import("../decode/block.zig");
const spsc = @import("../decode/scene_queue.zig");
const graph = @import("../graph/graph.zig");
const max_channels = @import("../graph/format.zig").max_channels;
const playback = @import("track_graph.zig");
const dsp = @import("../nodes/dsp.zig");
const rate_bridge = @import("post_rate.zig");
const rate_bridge_filter_radius = @import("../nodes/resampler.zig").Resampler(2).radius;

pub const MediaPoint = struct {
    generation: u64,
    frame: u64,
    sample_rate: u32 = 48000,
};

/// Sole consumer of one track's owned decoder slots. In-flight leases held
/// across callback boundaries prevent producer reuse until the last sample.
pub const Lane = struct {
    queue: *spsc.SceneQueue,
    track: *playback.Track,
    accepted_generation: u64,
    media_offset: i64 = 0,
    lease: ?spsc.SceneQueue.Lease = null,
    offset: usize = 0,
    producer_finished: std.atomic.Value(bool) = .init(false),
    bridge: ?rate_bridge.Bridge = null,
    released: usize = 0,
    gain_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1))),
    gain: dsp.Ramp = .{},
    gain_initialized: bool = false,
    // Native SRC input index of the first effect-only sample. Only samples
    // before this boundary may publish a media position.
    tail_begin: ?u64 = null,
    last_media: ?MediaPoint = null,

    pub fn setGain(self: *Lane, gain: f32) void {
        self.gain_bits.store(@bitCast(gain), .release);
    }

    fn applyGain(self: *Lane, output: []f32) void {
        const target: f32 = @bitCast(self.gain_bits.load(.acquire));
        if (target != self.gain.target) {
            const frames = if (self.gain_initialized) self.outputRate() / 50 else 0;
            self.gain.set(target, frames);
        }
        self.gain_initialized = true;
        if (self.gain.remaining == 0 and self.gain.value == 1) return;
        const channels = self.track.layout.channels();
        for (0..output.len / channels) |i| {
            const g = self.gain.next();
            for (output[i * channels ..][0..channels]) |*x| x.* *= g;
        }
    }

    pub fn outputRate(self: *const Lane) u32 {
        return if (self.bridge) |*bridge| bridge.output_rate else self.track.rate;
    }

    pub fn available(self: *Lane) usize {
        while (true) {
            if (self.lease) |lease| {
                if (lease.generation == self.accepted_generation and self.offset < lease.block.frames)
                    return lease.block.frames - self.offset;
                self.release();
            }
            self.lease = self.queue.acquire();
            self.offset = 0;
            if (self.lease == null) return 0;
        }
    }

    // The legacy program edge transports media PCM only. Effect-only audio
    // is drained by the presentation Pair, not by an edge with no timing sideband.
    pub fn prepareOutput(self: *Lane, graph_frame: u64, presentation_ns: ?u64) !usize {
        return self.prepareOutputAt(graph_frame, RenderTime.fromPrediction(presentation_ns));
    }

    pub fn prepareOutputAt(self: *Lane, graph_frame: u64, time: RenderTime) !usize {
        return self.mediaOutput(try self.prepare(graph_frame, time, false));
    }

    fn nativeTime(bridge: *const rate_bridge.Bridge, time: RenderTime, source_frame: u64) RenderTime {
        return if (time == .projected)
            RenderTime.fromPrediction(bridge.presentationFor(time.projected, source_frame))
        else time;
    }

    fn prepare(self: *Lane, graph_frame: u64, time: RenderTime, include_tail: bool) !usize {
        const bridge = if (self.bridge) |*value| value else {
            const queued = self.available();
            if (!include_tail or queued != 0 or !self.producer_finished.load(.acquire)) return queued;
            // Acquire the terminal flag before the second queue check.
            const confirmed = self.available();
            return if (confirmed != 0) confirmed else self.track.tailFrames();
        };
        var pcm: [graph.block_frames * max_channels]f32 = undefined;
        while (bridge.available() < graph.block_frames) {
            var queued = self.available();
            const terminal = queued == 0 and self.producer_finished.load(.acquire);
            if (terminal) queued = self.available();
            if (queued == 0) {
                if (!terminal) break;
                const native_frame = bridge.expected() orelse break;
                const left = if (include_tail) self.track.tailFrames() else 0;
                if (left == 0) {
                    bridge.finish();
                    break;
                }
                const room = bridge.src.writableFrames() -| rate_bridge_filter_radius;
                const frames = @min(graph.block_frames, left, room);
                if (frames == 0) return error.ResamplerCapacity;
                const data = pcm[0 .. frames * bridge.channels];
                if (self.tail_begin == null) self.tail_begin = bridge.src.input_frame;
                const count = self.track.renderTailAt(graph_frame, nativeTime(bridge, time, native_frame), data);
                if (count == 0 or count > frames) return error.TrackNotReady;
                bridge.append(data[0 .. count * bridge.channels]);
                continue;
            }
            const lease = self.lease.?;
            const first = lease.block.first_media_frame + self.offset;
            const discontinuity = (self.offset == 0 and lease.block.discontinuity) or bridge.expected() != first;
            if (discontinuity) {
                bridge.finish();
                if (bridge.available() > 0) break;
                bridge.begin(first);
                self.track.reset();
            }
            const frames: usize = @min(graph.block_frames, queued);
            if (!bridge.canAppend(frames)) return error.ResamplerCapacity;
            const data = pcm[0 .. frames * bridge.channels];
            try self.track.renderAt(lease.block, self.offset, frames, graph_frame, nativeTime(bridge, time, first), data);
            bridge.append(data);
            self.offset += frames;
            if (self.offset == lease.block.frames) self.release();
        }
        return bridge.available();
    }

    /// Output count for a native interval at the current rational SRC phase.
    fn before(bridge: *const rate_bridge.Bridge, source_end: u64) usize {
        const bound = @as(u128, source_end) * bridge.output_rate;
        if (bound <= bridge.src.position) return 0;
        return @intCast((bound - 1 - bridge.src.position) / bridge.source_rate + 1);
    }

    /// Output samples strictly before a media target, evaluated at the
    /// currently consumable source phase (not a rendered/queued timestamp).
    /// The caller has already established that media is available.
    fn framesBefore(self: *const Lane, start: MediaPoint) usize {
        if (start.frame == 0) return 0;
        const scale: u32, const step: u32, const position: i128 = if (self.bridge) |*bridge|
            .{ bridge.output_rate, bridge.source_rate, (@as(i128, bridge.origin.?) + self.media_offset) * bridge.output_rate + bridge.src.position }
        else
            .{ 1, 1, @as(i128, self.lease.?.block.first_media_frame) + self.offset + self.media_offset };
        const numerator = @as(u128, start.frame) * self.track.rate * scale;
        const target = (numerator + start.sample_rate - 1) / start.sample_rate;
        const remaining = if (position < 0) target +| @abs(position) else target -| @as(u128, @intCast(position));
        const frames = (remaining +| (step - 1)) / step;
        return @intCast(@min(frames, std.math.maxInt(usize)));
    }

    fn mediaOutput(self: *Lane, ready: usize) usize {
        if (self.bridge) |*bridge| return if (self.tail_begin) |first| @min(ready, before(bridge, first)) else ready;
        return @min(ready, self.available());
    }

    fn mediaEnded(self: *Lane) bool {
        return self.producer_finished.load(.acquire) and self.available() == 0;
    }

    fn tailOutputRemaining(self: *const Lane) usize {
        if (self.bridge) |*bridge| {
            if (self.tail_begin == null) return 0;
            const end = bridge.stop orelse bridge.src.input_frame +| @as(u64, self.track.tailFrames());
            return before(bridge, end);
        }
        return self.track.tailFrames();
    }

    pub fn finished(self: *Lane) bool {
        if (!self.mediaEnded()) return false;
        if (self.bridge) |*bridge| {
            if (bridge.available() != 0) return false;
            if (bridge.stop != null) return true;
            if (self.track.tailFrames() != 0) return false;
            // Last media/tail may have used the exact output block boundary.
            // Commit only the sinc padding here, never an unrendered effect tail.
            bridge.finish();
            return bridge.available() == 0;
        }
        return self.track.tailFrames() == 0;
    }

    /// Called with the producer suspended or on the consumer between pulls.
    /// Stale queued frames are discarded using the generation tag.
    pub fn setGeneration(self: *Lane, generation: u64) void {
        self.accepted_generation = generation;
        self.tail_begin = null;
        self.last_media = null;
        self.track.reset();
        if (self.bridge) |*bridge| bridge.reset();
    }

    pub fn release(self: *Lane) void {
        if (self.lease) |lease| {
            self.queue.release(lease);
            self.released +%= 1;
        }
        self.lease = null;
        self.offset = 0;
    }

    pub fn pull(
        self: *Lane,
        frames: usize,
        graph_first_frame: u64,
        presentation_ns: ?u64,
        output: []f32,
    ) !MediaPoint {
        return self.pullAt(frames, graph_first_frame, RenderTime.fromPrediction(presentation_ns), output);
    }

    pub fn pullAt(self: *Lane, frames: usize, graph_first_frame: u64, time: RenderTime, output: []f32) !MediaPoint {
        if (self.bridge) |*bridge| {
            if (frames == 0 or frames > self.mediaOutput(bridge.available())) return error.TrackNotReady;
            const frame = bridge.pull(output);
            self.applyGain(output);
            const media = self.mediaPoint(frame);
            self.last_media = media;
            return media;
        }
        if (frames == 0 or frames > self.available()) return error.TrackNotReady;
        const lease = self.lease.?;
        try self.track.renderAt(lease.block, self.offset, frames, graph_first_frame, time, output);
        self.applyGain(output);
        self.offset += frames;
        const frame = lease.block.first_media_frame + self.offset - 1;
        const media = self.mediaPoint(frame);
        self.last_media = media;
        if (self.offset == lease.block.frames) self.release();
        return media;
    }

    fn pullTail(self: *Lane, frames: usize, graph_frame: u64, time: RenderTime, output: []f32) !void {
        if (frames == 0 or output.len != frames * self.track.layout.channels()) return error.InvalidTrackSlice;
        if (self.bridge) |*bridge| {
            if (frames > bridge.available() or self.mediaOutput(frames) != 0) return error.TrackNotReady;
            _ = bridge.pull(output);
        } else if (self.track.renderTailAt(graph_frame, time, output) != frames) {
            return error.TrackNotReady;
        }
        self.applyGain(output);
    }

    fn mediaPoint(self: *const Lane, frame: u64) MediaPoint {
        const shifted: u64 = if (self.media_offset < 0) frame -| @as(u64, @abs(self.media_offset)) else frame +| @as(u64, @intCast(self.media_offset));
        return .{ .generation = self.accepted_generation, .frame = shifted, .sample_rate = self.track.rate };
    }
};

pub const Fade = struct {
    desired_start: u64,
    frames: usize,
    rendered: usize = 0,
    media_start: ?MediaPoint = null,
    media_reached: bool = false,
    drain: ?struct {
        first_progress: f32,
        first_rendered: usize,
        frames: usize,
    } = null,

    fn remaining(self: Fade) usize {
        if (self.drain) |tail| return tail.frames -| (self.rendered - tail.first_rendered);
        return self.frames -| self.rendered;
    }

    fn progress(self: Fade, offset: usize) f32 {
        if (self.drain) |tail| {
            const t = @as(f32, @floatFromInt(self.rendered - tail.first_rendered + offset)) /
                @as(f32, @floatFromInt(tail.frames));
            return tail.first_progress + (1 - tail.first_progress) * t;
        }
        return @as(f32, @floatFromInt(self.rendered + offset)) / @as(f32, @floatFromInt(self.frames));
    }
};

pub const Overlap = struct {
    outgoing: MediaPoint,
    incoming: MediaPoint,
    offset: usize,
    progress: f32,
};

pub const Output = struct {
    overlap: ?Overlap = null,
    /// Tracks advance only when actual samples were rendered. An underrun
    /// contains zeros and does not fabricate a new position.
    point: ?MediaPoint = null,
    point_offset: usize = 0,
    missing: bool = false,
    /// Any samples summed both source lanes in this pull, including an
    /// overlap that has already completed/rejected by the end of the block.
    mixed: bool = false,
    promoted: bool = false,
    rejected: bool = false,
    released: bool = false,
    follow_starved: bool = false,
    ended: bool = false,
};

/// Independent spatial/PCM renderers feed one final crossfade on the callback.
/// The containing audio engine keeps each Lane object alive until its render
/// ownership changes at a callback boundary. Null timestamp uses fixed head.
pub const Pair = struct {
    lead: *Lane,
    following: ?*Lane = null,
    fade: ?Fade = null,
    recovery: ?struct {
        generation: u64,
        from: f32,
        frames: usize,
        rendered: usize = 0,
    } = null,

    pub fn prepare(self: *Pair, following: *Lane, desired_start: u64, frames: usize) !void {
        if (self.lead == following or self.lead.outputRate() != following.outputRate() or
            !self.lead.track.layout.eql(&following.track.layout)) return error.TrackRouteMismatch;
        self.following = following;
        self.fade = .{ .desired_start = desired_start, .frames = frames };
    }

    pub fn prepareAtMedia(self: *Pair, following: *Lane, start: MediaPoint, frames: usize) !void {
        if (start.sample_rate == 0) return error.InvalidSampleRate;
        try self.prepare(following, 0, frames);
        self.setFadeMediaStart(start);
    }

    pub fn setFadeMediaStart(self: *Pair, start: MediaPoint) void {
        if (self.fade) |*fade| {
            if (fade.rendered == 0 and start.sample_rate != 0) {
                fade.media_start = start;
                fade.media_reached = false;
            }
        }
    }

    /// The surviving lane still belongs to Pair while its post-handoff
    /// gain envelope is audible, even after the Fade has been retired.
    pub fn transitionActive(self: *const Pair) bool {
        if (self.recovery) |gain| {
            if (gain.generation == self.lead.accepted_generation and gain.rendered < gain.frames) return true;
        }
        if (self.fade) |fade| {
            if (fade.media_start) |start| if (start.generation != self.lead.accepted_generation) return false;
            return fade.rendered != 0 and fade.remaining() != 0;
        }
        return false;
    }

    fn recoveryFrames(rate: u32) usize {
        // Using device samples makes this 5 ms at any practical output rate.
        return @max(2, rate / 200);
    }

    fn recover(self: *Pair, next: *const Lane, gain: f32) void {
        if (gain < 1) self.recovery = .{
            .generation = next.accepted_generation,
            .from = gain,
            .frames = recoveryFrames(next.outputRate()),
        };
    }

    fn recoveryRemaining(self: *Pair) usize {
        if (self.recovery) |value| {
            if (value.generation == self.lead.accepted_generation) return value.frames - value.rendered;
            self.recovery = null;
        }
        return 0;
    }

    fn applyRecovery(self: *Pair, samples: []f32, channels: usize) void {
        const count = @min(self.recoveryRemaining(), samples.len / channels);
        if (count == 0) return;
        const recovery = &self.recovery.?;
        for (0..count) |i| {
            const x = @as(f32, @floatFromInt(recovery.rendered + i + 1)) / @as(f32, @floatFromInt(recovery.frames));
            const gain = recovery.from + (1 - recovery.from) * (x * x * (3 - 2 * x));
            for (samples[i * channels ..][0..channels]) |*sample| sample.* *= gain;
        }
        recovery.rendered += count;
        if (recovery.rendered == recovery.frames) self.recovery = null;
    }

    pub fn pull(self: *Pair, output: []f32, graph_first: u64, first_presentation_ns: ?u64) !Output {
        return self.pullAt(output, graph_first, RenderTime.fromPrediction(first_presentation_ns));
    }

    pub fn pullAt(self: *Pair, output: []f32, graph_first: u64, first_time: RenderTime) !Output {
        const channels = self.lead.track.layout.channels();
        const rate = self.lead.outputRate();
        if (output.len % channels != 0) return error.InvalidTrackSlice;
        const total = output.len / channels;
        var position: usize = 0;
        var incoming: [graph.block_frames * max_channels]f32 = undefined;
        var dry: [graph.block_frames * max_channels]f32 = undefined;
        var result: Output = .{};
        const initial_lead = self.lead;
        const initial_follow = self.following;
        const lead_released = initial_lead.released;
        const follow_released = if (initial_follow) |next| next.released else 0;
        while (position < total) {
            const first = graph_first + position;
            const projected = first_time.advance(@as(u64, position) * std.time.ns_per_s / rate);
            const ready = try self.lead.prepare(first, projected, true);
            const media_ready = self.lead.mediaOutput(ready);
            const draining = ready != 0 and media_ready == 0;
            var frames: usize = @min(graph.block_frames, total - position);
            if (self.following) |next| handoff: {
                const outgoing_ended = media_ready == 0 and self.lead.mediaEnded();
                const fade = if (self.fade) |*value| value else break :handoff;
                if (fade.media_start) |start| {
                    if (start.generation != self.lead.accepted_generation) {
                        self.reject();
                        result.rejected = true;
                        break :handoff;
                    }
                    if (fade.frames != 0 and !fade.media_reached and media_ready != 0) {
                        const until = self.lead.framesBefore(start);
                        if (until != 0) {
                            frames = @min(frames, until);
                            break :handoff;
                        }
                        fade.media_reached = true;
                    }
                }
                const before_fade = if (fade.media_start != null) !fade.media_reached else first < fade.desired_start;
                if (!outgoing_ended and before_fade) {
                    if (fade.media_start == null) frames = @min(frames, fade.desired_start - first);
                    break :handoff;
                }
                if (ready == 0 and !outgoing_ended) break :handoff;
                const recovery_left = self.recoveryRemaining();
                if (!outgoing_ended and recovery_left != 0) {
                    // Restore the prior surviving lane before starting a new
                    // overlap. The media cursor continues without delay.
                    frames = @min(frames, recovery_left);
                    break :handoff;
                }
                const next_ready = try next.prepare(first, projected, true);
                const available_incoming = next.mediaOutput(next_ready);
                if (available_incoming == 0) {
                    if (next.mediaEnded()) {
                        // No successor media remain. Its unpresented effects
                        // cannot substitute for the next track.
                        self.reject();
                        result.rejected = true;
                    } else if (fade.rendered != 0 and ready != 0) {
                        result.overlap = null;
                        result.follow_starved = true;
                        frames = @min(frames, if (draining) ready else media_ready);
                        const target = output[position * channels ..][0 .. frames * channels];
                        if (draining) {
                            try self.lead.pullTail(frames, first, projected, target);
                        } else {
                            result.point = try self.lead.pullAt(frames, first, projected, target);
                            result.point_offset = position + frames - 1;
                        }
                        const t = fade.progress(0);
                        for (target) |*value| value.* = dsp.crossfade(value.*, 0, t);
                        position += frames;
                        continue;
                    }
                    break :handoff;
                }
                if (outgoing_ended and (!draining or fade.remaining() == 0 or before_fade or recovery_left != 0)) {
                    // A gapless/immediate handoff must not wait for or mix
                    // the previous song's effects into an otherwise dry track.
                    self.promote();
                    result.promoted = true;
                    continue;
                }
                if (fade.remaining() == 0) break :handoff;
                if (draining) {
                    const tail_remaining = @max(self.lead.tailOutputRemaining(), recoveryFrames(rate));
                    if (tail_remaining < fade.remaining()) {
                        // Re-anchor the same fade if EOF (or a refill gap)
                        // shortened its outgoing audio. Never force a
                        // one-sample ramp if the remaining renderer tail is
                        // shorter than the terminal recovery envelope.
                        fade.drain = .{
                            .first_progress = fade.progress(0),
                            .first_rendered = fade.rendered,
                            .frames = tail_remaining,
                        };
                    }
                }
                const outgoing_ready = if (draining) ready else media_ready;
                frames = @min(frames, outgoing_ready, available_incoming, fade.remaining());
                if (frames == 0) break :handoff;
                const length = frames * channels;
                const outgoing_media = if (draining) point: {
                    try self.lead.pullTail(frames, first, projected, dry[0..length]);
                    break :point self.lead.last_media;
                } else try self.lead.pullAt(frames, first, projected, dry[0..length]);
                const incoming_media = try next.pullAt(frames, first, projected, incoming[0..length]);
                const target = output[position * channels ..][0..length];
                for (0..frames) |i| {
                    const index = i * channels;
                    const t = fade.progress(i + 1);
                    for (target[index..][0..channels], dry[index..][0..channels], incoming[index..][0..channels]) |*dst, a, b| {
                        dst.* = dsp.crossfade(a, b, t);
                    }
                }
                position += frames;
                result.mixed = true;
                fade.rendered += frames;
                if (fade.remaining() == 0) {
                    self.promote();
                    result.overlap = null;
                    result.point = incoming_media;
                    result.point_offset = position - 1;
                    result.promoted = true;
                } else if (outgoing_media) |outgoing| {
                    if (!draining) {
                        result.point = outgoing;
                        result.point_offset = position - 1;
                    }
                    result.overlap = .{
                        .outgoing = outgoing,
                        .incoming = incoming_media,
                        .offset = position - 1,
                        .progress = fade.progress(0),
                    };
                }
                continue;
            }
            result.overlap = null;
            if (ready == 0) {
                @memset(output[position * channels ..], 0);
                result.missing = !self.lead.finished() or self.following != null;
                break;
            }
            if (draining) {
                frames = @min(frames, ready);
                const target = output[position * channels ..][0 .. frames * channels];
                try self.lead.pullTail(frames, first, projected, target);
                self.applyRecovery(target, channels);
                position += frames;
                continue;
            }
            frames = @min(frames, media_ready);
            const target = output[position * channels ..][0 .. frames * channels];
            result.point = try self.lead.pullAt(frames, first, projected, target);
            self.applyRecovery(target, channels);
            position += frames;
            result.point_offset = position - 1;
        }
        result.ended = self.following == null and self.lead.finished();
        // There is no remaining media or DSP tail to carry this envelope.
        if (result.ended) self.recovery = null;
        result.released = lead_released != initial_lead.released or
            (if (initial_follow) |next| follow_released != next.released else false);
        return result;
    }

    pub fn reject(self: *Pair) void {
        if (self.fade) |fade| if (fade.rendered != 0 and fade.remaining() != 0) {
            if (fade.media_start == null or fade.media_start.?.generation == self.lead.accepted_generation)
                self.recover(self.lead, @sqrt(1 - fade.progress(0)));
        };
        if (self.following) |next| next.release();
        self.following = null;
        self.fade = null;
    }

    fn promote(self: *Pair) void {
        const next = self.following.?;
        self.recovery = null;
        if (self.fade) |fade| if (fade.rendered != 0 and fade.remaining() != 0) {
            self.recover(next, @sqrt(fade.progress(0)));
        };
        self.lead.release();
        self.lead = next;
        self.following = null;
        self.fade = null;
    }
};

test "decoded scenes hand off at sample boundary without shifting either media anchor" {
    const a = std.testing.allocator;
    const format: decoded.Format = .{ .ambisonics = .{ .order = 0 } };
    const layout: graph.Layout = .stereo;
    const limits: spsc.SceneQueue.Limits = .{ .format = format, .sample_rate = 48000, .max_frames = 16 };
    var lead_queue = try spsc.SceneQueue.init(a, 2, limits);
    defer lead_queue.deinit(a);
    var follow_queue = try spsc.SceneQueue.init(a, 2, limits);
    defer follow_queue.deinit(a);
    const lead_track = try playback.Track.create(a, 48000, format, .{ .speakers = .{ .layout = layout } });
    defer lead_track.destroy();
    const follow_track = try playback.Track.create(a, 48000, format, .{ .speakers = .{ .layout = layout } });
    defer follow_track.destroy();
    var lead: Lane = .{ .queue = &lead_queue, .track = lead_track, .accepted_generation = 1 };
    var follow: Lane = .{ .queue = &follow_queue, .track = follow_track, .accepted_generation = 2 };
    defer lead.release();
    defer follow.release();
    try lead_queue.tryPushTagged(1, .{
        .sample_rate = 48000,
        .first_media_frame = 9000,
        .frames = 8,
        .payload = .{ .ambisonics = .{ .format = .{ .order = 0 }, .planes = &.{&.{ 1, 1, 1, 1, 1, 1, 1, 1 }} } },
    });
    try follow_queue.tryPushTagged(2, .{
        .sample_rate = 48000,
        .first_media_frame = 42000,
        .frames = 8,
        .payload = .{ .ambisonics = .{ .format = .{ .order = 0 }, .planes = &.{&.{ 2, 2, 2, 2, 2, 2, 2, 2 }} } },
    });
    var pair: Pair = .{ .lead = &lead };
    try pair.prepare(&follow, 1802, 3);
    var out: [12]f32 = undefined;
    const first = try pair.pull(out[0..8], 1800, null);
    try std.testing.expectEqual(MediaPoint{ .generation = 1, .frame = 9003 }, first.point.?);
    try std.testing.expect(!first.promoted);
    try std.testing.expectEqual(@as(f32, 0.5), out[0]);
    try std.testing.expectEqual(@as(f32, 0.5), out[2]);
    const second = try pair.pull(out[8..], 1804, null);
    try std.testing.expect(second.promoted);
    try std.testing.expectEqual(MediaPoint{ .generation = 2, .frame = 42003 }, second.point.?);
    try std.testing.expectEqual(@as(f32, 1), out[10]);
}

test "mixed beds and authored objects reach the final overlap with one HRIR per lane" {
    const a = std.testing.allocator;
    const hrtf = @import("hrtf.zig");
    const bank: hrtf.Bank = .{
        .sample_rate = 48000,
        .taps = 2,
        .directions = &.{.{ .x = 1, .y = 0, .z = 0 }},
        .impulse = &.{ .{ 0.5, -0.25 }, .{ 0.125, 0.75 } },
    };
    for ([_]bool{ false, true }) |bed_first| {
        const formats = [_]decoded.Format{
            if (bed_first) .{ .channel_bed = .mono } else .{ .objects = .{ .maximum_objects = 1 } },
            if (bed_first) .{ .objects = .{ .maximum_objects = 1 } } else .{ .channel_bed = .mono },
        };
        var q0 = try spsc.SceneQueue.init(a, 2, .{ .format = formats[0], .sample_rate = 48000, .max_frames = 8 });
        defer q0.deinit(a);
        var q1 = try spsc.SceneQueue.init(a, 2, .{ .format = formats[1], .sample_rate = 48000, .max_frames = 8 });
        defer q1.deinit(a);
        const tr0 = try playback.Track.create(a, 48000, formats[0], .{ .headphones = .{ .bank = &bank } });
        defer tr0.destroy();
        const tr1 = try playback.Track.create(a, 48000, formats[1], .{ .headphones = .{ .bank = &bank } });
        defer tr1.destroy();
        for ([_]*spsc.SceneQueue{ &q0, &q1 }, formats, [_]u64{ 9000, 42000 }, [_]f32{ 0.5, -0.25 }, 0..) |q, format, start, value, i| {
            const input: [8]f32 = @splat(value);
            const payload: decoded.Payload = if (format == .channel_bed)
                .{ .pcm = .{ .layout = .mono, .interleaved = &input } }
            else
                .{ .objects = .{ .first_frame = start, .frames = input.len, .planes = &.{.{
                    .id = 1,
                    .samples = &input,
                    .keys = &.{.{ .position = .{ 1, 0, 0 }, .frame = start }},
                }} } };
            try q.tryPushTagged(i + 1, .{ .sample_rate = 48000, .first_media_frame = start, .frames = input.len, .payload = payload });
        }
        var lead: Lane = .{ .queue = &q0, .track = tr0, .accepted_generation = 1 };
        var follow: Lane = .{ .queue = &q1, .track = tr1, .accepted_generation = 2 };
        defer lead.release();
        defer follow.release();
        var pair: Pair = .{ .lead = &lead };
        try pair.prepare(&follow, 2, 4);
        var out: [14]f32 = undefined;
        const left = try pair.pull(out[0..6], 0, null);
        try std.testing.expect(left.overlap != null);
        try std.testing.expectEqual(MediaPoint{ .generation = 1, .frame = 9002 }, left.point.?);
        const right = try pair.pull(out[6..], 3, null);
        try std.testing.expect(right.promoted);
        try std.testing.expectEqual(MediaPoint{ .generation = 2, .frame = 42004 }, right.point.?);
        for (0..7) |i| {
            const lead_wave: [2]f32 = if (i == 0) .{ 0.25, -0.125 } else .{ 0.3125, 0.25 };
            const follow_wave: [2]f32 = if (i == 2) .{ -0.125, 0.0625 } else .{ -0.15625, -0.125 };
            const t: f32 = @as(f32, @floatFromInt(@min(i -| 1, 4))) / 4;
            for (0..2) |ear| {
                const expected = @sqrt(1 - t) * lead_wave[ear] + @sqrt(t) * follow_wave[ear];
                try std.testing.expectApproxEqAbs(expected, out[2 * i + ear], 0.00001);
            }
        }
    }
}

test "withdrawing mid-overlap preserves the outgoing gain and restores unity continuously" {
    const a = std.testing.allocator;
    const fmt: decoded.Format = .{ .pcm = .stereo };
    const limits: spsc.SceneQueue.Limits = .{ .format = fmt, .sample_rate = 48000, .max_frames = 128 };
    var lead_queue = try spsc.SceneQueue.init(a, 4, limits);
    defer lead_queue.deinit(a);
    var follow_queue = try spsc.SceneQueue.init(a, 2, limits);
    defer follow_queue.deinit(a);
    const route: playback.Route = .{ .speakers = .{ .layout = .stereo } };
    const lead_track = try playback.Track.create(a, 48000, fmt, route);
    defer lead_track.destroy();
    const follow_track = try playback.Track.create(a, 48000, fmt, route);
    defer follow_track.destroy();
    const constant: [256]f32 = @splat(0.5);
    const zeros: [256]f32 = @splat(0);
    for (0..3) |i| try lead_queue.tryPushTagged(1, .{
        .sample_rate = 48000,
        .first_media_frame = 1000 + 128 * i,
        .frames = 128,
        .payload = .{ .pcm = .{ .layout = .stereo, .interleaved = &constant } },
    });
    try follow_queue.tryPushTagged(2, .{
        .sample_rate = 48000,
        .first_media_frame = 9000,
        .frames = 128,
        .payload = .{ .pcm = .{ .layout = .stereo, .interleaved = &zeros } },
    });
    var lead: Lane = .{ .queue = &lead_queue, .track = lead_track, .accepted_generation = 1 };
    var follow: Lane = .{ .queue = &follow_queue, .track = follow_track, .accepted_generation = 2 };
    defer lead.release();
    defer follow.release();
    var pair: Pair = .{ .lead = &lead };
    try pair.prepare(&follow, 0, 16);
    var pre: [16]f32 = undefined;
    const during = try pair.pull(&pre, 0, null);
    try std.testing.expect(during.overlap != null and !during.promoted);
    const last = pre[14];
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 * @sqrt(0.5)), last, 0.00001);
    pair.reject();
    try std.testing.expect(pair.transitionActive());
    var post: [256]f32 = undefined;
    const restored = try pair.pull(&post, 8, null);
    try std.testing.expect(restored.overlap == null and !restored.promoted);
    try std.testing.expectEqual(MediaPoint{ .generation = 1, .frame = 1135 }, restored.point.?);
    try std.testing.expect(post[0] >= last and post[0] - last < 0.0001);
    var prior = last;
    for (0..128) |i| {
        try std.testing.expect(post[2 * i] >= prior and post[2 * i] <= 0.5);
        try std.testing.expectEqual(post[2 * i], post[2 * i + 1]);
        prior = post[2 * i];
    }
    _ = try pair.pull(&post, 136, null);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), post[254], 0.00001);
    try std.testing.expect(!pair.transitionActive());
}
