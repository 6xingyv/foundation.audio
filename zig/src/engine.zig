pub const MixFallback = enum(u8) { none, unavailable_stems, invalid_schedule, late_source, buffer_starved };
const std = @import("std");
const decoder = @import("nodes/decoder.zig");
const c = decoder.c;
const dsp = @import("nodes/dsp.zig");
const queue = @import("queue.zig");
const Ring = @import("ring.zig").Ring;
const graph = @import("graph/graph.zig");
const PlaybackNodes = @import("nodes/playback.zig").PlaybackNodes;
const backend = @import("output/backend.zig");
const clock = @import("graph/clock.zig");
const Async = @import("graph/async.zig").Async;
const automix = @import("transition/automix.zig");
const separator = @import("nodes/separation.zig");
const MetadataFrame = struct { media_us: u64, duration_ms: u64, epoch: u64, index: i32, transition_id: u64 };
const History = struct { at: u64 = std.math.maxInt(u64), frame: ?MetadataFrame = null };
const Transition = struct {
    incoming: graph.Stereo = .{ 0, 0 },
    mix: f32 = -1,
    soundstage: bool = false,
    stems: bool = false,
    timing: graph.Stereo = .{ 0, 0 },
    voice_mix: f32 = 0,
    bed_mix: f32 = 0,
    style: i32 = 0,
    drum_loop_ms: i32 = 0,
};
const Frame = struct { pcm: graph.Stereo, transition: Transition, media_us: u64, duration: u64, generation: u64, index: i32, transition_id: u64 };
pub const DefaultRate = 48000;
pub const State = enum(u32) { stopped, playing, paused, buffering };
pub const Status = extern struct { position_ms: u64, duration_ms: u64, paused: u32, speed: f32, generation: u64 };
pub const Request = struct {
    kind: enum { play_path, play_fd, play_stream, play_source, rebase, add_path, add_fd, prepare_path, prepare_source, cancel_prepared, clear, select, move, seek, next, previous, stop, mode, crossfade, soundstage, mix_hints, separator, gain_enabled, gain_mode, gain, silence, metadata, shutdown },
    path: [:0]const u8 = "",
    a: i64 = 0,
    b: i64 = 0,
    value: f32 = 0,
    success: bool = false,
    bytes: ?[]u8 = null,
    epoch: u32 = 0,
    expected_generation: u64 = 0,
    transition_id: u64 = 0,
    duration_ms: u64 = 0,
    start_ms: u64 = 0,
    stream_gain_db: ?f32 = null,
    source: ?@import("audio_source.zig").Source = null,
    seek_ms: u64 = 0,
    separator_model: ?separator.Model = null,
    mix_hints: ?[10]i32 = null,
    done: std.atomic.Value(bool) = .init(false),
};

/// The worker owns the queue, decoders and DSP. Render owns only its ramp and
/// consumes fixed-size PCM records. Neither locks nor allocations occur there.
pub const Engine = struct {
    allocator: std.mem.Allocator,
    output: Ring(Frame),
    device: ?backend.Device = null,
    rate: u32 = DefaultRate,
    render_nodes: PlaybackNodes = undefined,
    render_graph: graph.Live = undefined,
    render_eq_enabled: bool = false,
    graph_frame: u64 = 0,
    graph_clock: clock.Clock = .{},
    reset_graph: std.atomic.Value(bool) = .init(true),
    graph_floor: u64 = 0,
    graph_latency: usize = 0,
    last_render_plan: ?*graph.Plan = null,
    graph_history: []History = &.{},
    graph_audible_until: u64 = 0,
    separator_node: ?*Async = null,
    incoming_separator_node: ?*Async = null,
    paired_separator: bool = false,
    render_separator: ?*Async = null,
    render_incoming_separator: ?*Async = null,
    thread: ?std.Thread = null,
    request: std.atomic.Value(?*Request) = .init(null),
    api_busy: std.atomic.Value(bool) = .init(false),
    stream_epoch: std.atomic.Value(u32) = .init(0),
    resume_at: @import("atomic.zig").U64 = .init(0),
    alive: bool = true,
    paused: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(true),
    state: std.atomic.Value(u32) = .init(@backingInt(State.stopped)),
    position: @import("atomic.zig").U64 = .init(0),
    duration: @import("atomic.zig").U64 = .init(0),
    generation: @import("atomic.zig").U64 = .init(0),
    index: std.atomic.Value(i32) = .init(-1),
    presented_transition: @import("atomic.zig").U64 = .init(0),
    mix_fallback: std.atomic.Value(MixFallback) = .init(.none),
    executed_style: std.atomic.Value(automix.MixStyle) = .init(.blend),
    executed_span_ms: std.atomic.Value(u32) = .init(0),
    underruns: @import("atomic.zig").U64 = .init(0),
    rms: std.atomic.Value(u32) = .init(0),
    spectrum: @import("nodes/spectrum.zig").OutputSpectrum = .{},
    spectrum_generation: u64 = 0,
    spectrum_active: bool = false,
    last_error: std.atomic.Value(u32) = .init(0),
    source_failed: std.atomic.Value(bool) = .init(false),
    queue: queue.Queue,
    mode: queue.Mode = .once,
    current: ?decoder.Decoder = null,
    stream_worker: ?*@import("nodes/stream_decoder.zig").Worker = null,
    stream_duration: u64 = 0,
    stream_gain: f32 = 1,
    stream_ready: bool = false,
    stream_index: i32 = -1,
    stream_buffer: [1024]f32 = undefined,
    follow_stream: ?*@import("nodes/stream_decoder.zig").Worker = null,
    follow_stream_duration: u64 = 0,
    follow: ?decoder.Decoder = null,
    follow_index: ?usize = null,
    follow_transition: u64 = 0,
    active_transition: u64 = 0,
    pcm: []const f32 = &.{},
    pcm_offset: usize = 0,
    follow_pcm: []const f32 = &.{},
    follow_offset: usize = 0,
    automation: ?automix.Schedule = null,
    mix_hints: ?[10]i32 = null,
    follow_cursor: @import("nodes/time_stretch.zig").Cursor = .{},
    lead_cursor: @import("nodes/time_stretch.zig").Cursor = .{},
    lead_stretch: bool = false,
    sing_ratio: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1))),
    // Silence removal can leave gaps in the original media timeline. Keep the
    // timestamp alongside the stretch cursor's lookahead, not the decoder head.
    lead_positions: [8192]u64 = undefined,
    lead_eof: ?u64 = null,
    mix_started_at: ?u64 = null,
    mix_availability: f32 = 1,
    last_incoming: graph.Stereo = .{ 0, 0 },
    handoff_ready: bool = false,
    promoted_pcm: [8192]f32 = undefined,
    resume_pcm: []const f32 = &.{},
    decoded_frames: u64 = 0,
    follow_frames: u64 = 0,
    sequence: u64 = 0,
    crossfade_ms: u32 = 0,
    soundstage: bool = false,
    gain_enabled: bool = false,
    album_gain: bool = false,
    current_gain: f32 = 1,
    follow_gain: f32 = 1,
    silence_enabled: bool = false,
    silence_threshold: f32 = 0.0031622777,
    silence_ms: u32 = 500,
    silence: ?dsp.Silence = null,
    silence_base: u64 = 0,
    equalizer_settings: std.atomic.Value(u32) = .init(0),
    ramp: dsp.Ramp = .{},
    render_paused: bool = false,
    metadata: []u8 = &.{},
    previous_metadata: []u8 = &.{},

    pub fn create(allocator: std.mem.Allocator, headless: bool) !*Engine {
        return createWithRate(allocator, headless, 0);
    }
    pub fn createWithRate(allocator: std.mem.Allocator, headless: bool, requested_rate: u32) !*Engine {
        return createWithBackend(allocator, if (headless) null else @import("output/miniaudio.zig").openDefault, requested_rate);
    }
    pub fn createWithBackend(allocator: std.mem.Allocator, open_backend: ?backend.Open, headless_rate: u32) !*Engine {
        const self = try allocator.create(Engine);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .output = try Ring(Frame).init(allocator, 65536), .queue = queue.Queue.init(allocator) };
        self.rate = if (headless_rate != 0) headless_rate else DefaultRate;
        self.queue.random = .init(c.fa_monotonic_ns());
        errdefer self.output.deinit(allocator);
        if (open_backend) |open_device| {
            const device = try open_device(renderCallback, self);
            self.device = device;
            self.rate = device.sample_rate;
        }
        errdefer self.closeDevice();
        if (self.rate == 0) return error.InvalidOutputFormat;
        self.render_nodes = PlaybackNodes.init(&self.equalizer_settings);
        self.render_nodes.separated_mixer.voice_target = &self.render_nodes.stems.gain[0];
        self.graph_history = try allocator.alloc(History, separatorLatency(self.rate) + graph.block_frames);
        @memset(self.graph_history, .{});
        errdefer allocator.free(self.graph_history);
        self.render_graph = .{ .current = try self.render_nodes.compile(allocator, self.rate, false, null) };
        errdefer self.render_graph.deinit();
        self.thread = try std.Thread.spawn(.{}, worker, .{self});
        return self;
    }
    pub fn destroy(self: *Engine) void {
        var request: Request = .{ .kind = .shutdown };
        _ = self.submit(&request);
        self.thread.?.join();
        self.closeDevice();
        self.render_graph.deinit();
        if (self.separator_node) |sep| sep.release();
        if (self.incoming_separator_node) |sep| sep.release();
        self.allocator.free(self.graph_history);
        self.releaseQueue();
        self.queue.deinit();
        self.output.deinit(self.allocator);
        self.allocator.free(self.metadata);
        self.allocator.free(self.previous_metadata);
        const allocator = self.allocator;
        allocator.destroy(self);
    }
    pub fn submit(self: *Engine, request: *Request) bool {
        request.epoch = switch (request.kind) {
            .play_path, .play_fd, .play_stream, .play_source, .stop, .shutdown, .select, .next, .previous => self.stream_epoch.fetchAdd(1, .acq_rel) +% 1,
            else => self.stream_epoch.load(.acquire),
        };
        while (self.api_busy.cmpxchgWeak(false, true, .acquire, .monotonic) != null) c.fa_sleep_ms(1);
        defer self.api_busy.store(false, .release);
        self.request.store(request, .release);
        while (!request.done.load(.acquire)) c.fa_sleep_ms(1);
        return request.success;
    }
    pub fn setPaused(self: *Engine, paused: bool) void {
        self.resume_at.store(0, .release);
        self.paused.store(paused, .release);
    }
    pub fn scheduleResume(self: *Engine, deadline: u64) void {
        self.resume_at.store(deadline, .release);
    }
    pub fn status(self: *const Engine) Status {
        return .{ .position_ms = self.position.load(.acquire), .duration_ms = self.duration.load(.acquire), .paused = @intFromBool(self.paused.load(.acquire)), .speed = 1, .generation = self.generation.load(.acquire) };
    }
    pub fn presentedSpectrum(self: *Engine) @import("nodes/spectrum.zig").Power {
        if (self.state.load(.acquire) == 0 or self.paused.load(.acquire)) return .{};
        const delay_ns = self.outputDelay();
        if (delay_ns < 0) return self.spectrum.read();
        // Approximate one display frame of readback/render lead. A backend timestamp
        // anchors this to the device queue rather than the decoder's media position.
        const lag_ms: u64 = @intCast(@max(0, @divTrunc(delay_ns, 1000000) - 16));
        const now = c.fa_monotonic_ns() / 1000000;
        return self.spectrum.readAt(@truncate(now -| lag_ms));
    }
    pub fn visualSpectrum(self: *Engine) @import("nodes/spectrum.zig").Power {
        if (self.state.load(.acquire) == 0 or self.paused.load(.acquire)) return .{};
        const lag: u32 = @intCast(@max(0, @divTrunc(self.outputDelay(), 1000000) - 16));
        const now: u32 = @truncate(c.fa_monotonic_ns() / 1000000);
        return self.spectrum.visual.read(now, now -% lag);
    }
    fn outputDelay(self: *const Engine) i64 {
        const device = self.device orelse return -1;
        return device.ops.presentation_delay_ns(device.context);
    }
    fn startDevice(self: *Engine) bool {
        const device = self.device orelse return true;
        return device.ops.start(device.context);
    }
    fn stopDevice(self: *Engine) void {
        if (self.device) |device| device.ops.stop(device.context);
    }
    fn closeDevice(self: *Engine) void {
        if (self.device) |device| device.ops.close(device.context);
    }
    fn releaseQueue(self: *Engine) void {
        for (self.queue.entries.items) |entry| switch (entry.item) {
            .fd => |fd| decoder.close(fd),
            .path => {},
        };
    }
    fn clearQueue(self: *Engine) void {
        self.mix_hints = null;
        self.releaseQueue();
        self.queue.deinit();
        self.queue = queue.Queue.init(self.allocator);
    }
    fn closeDecoders(self: *Engine) void {
        if (self.stream_worker) |stream| stream.deinit();
        self.stream_worker = null;
        self.stream_index = -1;
        self.active_transition = 0;
        if (self.current) |*current| current.deinit();
        if (self.silence) |*silence| silence.deinit();
        self.current = null;
        self.discardFollow();
        self.resetLeadStretch();
        self.silence = null;
        self.pcm = &.{};
        self.resume_pcm = &.{};
        self.pcm_offset = 0;
    }
    fn stop(self: *Engine) void {
        self.resume_at.store(0, .release);
        self.stopDevice();
        self.closeDecoders();
        self.source_failed.store(false, .release);
        self.output.reset();
        self.presented_transition.store(0, .release);
        self.reset_graph.store(true, .release);
        self.finished.store(true, .release);
        self.state.store(@backingInt(State.stopped), .release);
        self.position.store(0, .release);
        self.duration.store(0, .release);
    }
    fn open(self: *Engine, entry: queue.Entry) !decoder.Decoder {
        const rate = self.rate;
        return switch (entry.item) {
            .path => |path| decoder.Decoder.openPath(self.allocator, path, rate, 2),
            .fd => |fd| decoder.Decoder.openFd(self.allocator, fd, rate, 2),
        };
    }
    fn setCrossfade(self: *Engine, milliseconds: u32) void {
        if (self.crossfade_ms == milliseconds) return;
        self.crossfade_ms = milliseconds;
        if (milliseconds == 0) self.discardFollow();
    }
    fn entryGain(self: *Engine, entry: queue.Entry, source: *decoder.Decoder) f32 {
        if (!self.gain_enabled) return 1;
        const db = if (entry.gain_override) entry.gain_db else (if (self.album_gain) source.replayGain("replaygain_album_gain") else null) orelse
            source.replayGain("replaygain_track_gain");
        return dsp.gain(db orelse 0);
    }
    fn start(self: *Engine, index: usize) !void {
        return self.startWithPause(index, false);
    }
    fn startWithPause(self: *Engine, index: usize, paused: bool) !void {
        if (index >= self.queue.entries.items.len) return error.InvalidIndex;
        // Open before disturbing an existing track; a broken queue item must
        // not destroy the current playback session.
        var next = try self.open(self.queue.entries.items[index]);
        const metadata = @import("metadata.zig").wire(self.allocator, &next) catch |err| {
            next.deinit();
            return err;
        };
        try self.install(next, metadata, paused, 0);
        self.queue.commit(index, self.mode);
        self.index.store(@intCast(index), .release);
        self.current_gain = self.entryGain(self.queue.entries.items[index], &self.current.?);
    }
    fn install(self: *Engine, next: decoder.Decoder, metadata: []u8, paused: bool, position_ms: u64) !void {
        self.stop();
        self.allocator.free(self.previous_metadata);
        self.previous_metadata = &.{};
        self.allocator.free(self.metadata);
        self.metadata = metadata;
        self.current_gain = 1;
        self.current = next;
        self.decoded_frames = position_ms * self.rate / 1000;
        self.sequence +%= 1;
        self.index.store(-1, .release);
        self.position.store(position_ms, .release);
        self.generation.store(self.sequence, .release);
        self.duration.store(next.duration_ms, .release);
        self.paused.store(paused, .release);
        self.render_paused = paused;
        self.ramp = .{ .value = if (paused) 0 else 1, .target = if (paused) 0 else 1 };
        try self.resetSilence();
        self.finished.store(false, .release);
        self.state.store(@backingInt(if (paused) State.paused else State.buffering), .release);
        if (!self.startDevice()) {
            self.stop();
            return error.AudioDeviceUnavailable;
        }
    }
    fn handle(self: *Engine, r: *Request) !void {
        switch (r.kind) {
            .play_source => {
                if (r.start_ms > 1_000_000_000_000 or r.duration_ms > 1_000_000_000_000 or r.seek_ms > 1_000_000_000_000) return error.InvalidTimeline;
                self.stop();
                self.clearQueue();
                const rate = self.rate;
                self.stream_worker = try @import("nodes/stream_decoder.zig").Worker.open(self.allocator, r.source.?, r.a != 0, rate, r.seek_ms);
                self.allocator.free(self.metadata);
                self.metadata = &.{};
                self.stream_gain = 1;
                self.stream_ready = false;
                self.stream_duration = r.duration_ms;
                self.sequence +%= 1;
                self.position.store(r.start_ms, .release);
                self.duration.store(r.duration_ms, .release);
                self.generation.store(self.sequence, .release);
                self.index.store(-1, .release);
                self.paused.store(r.b != 0, .release);
                self.render_paused = r.b != 0;
                self.ramp = .{ .value = if (r.b != 0) 0 else 1, .target = if (r.b != 0) 0 else 1 };
                self.finished.store(false, .release);
                self.state.store(@backingInt(if (r.b != 0) State.paused else State.buffering), .release);
            },
            .play_stream => {
                if (r.start_ms > 1_000_000_000_000 or r.duration_ms > 1_000_000_000_000) return error.InvalidTimeline;
                // Release an old blocked network decoder before opening the
                // replacement. submit() already invalidated its epoch.
                self.stop();
                var next = try decoder.Decoder.openStream(self.allocator, @intCast(r.a), &self.stream_epoch, r.epoch, if (r.path.len == 0) null else r.path, self.rate);
                var owned = true;
                errdefer if (owned) next.deinit();
                const header = next.stream_header.?;
                if (header.start_position_ms > 1_000_000_000_000) return error.InvalidTimeline;
                if (r.expected_generation != 0 and header.generation != 0 and header.generation != r.expected_generation) return error.StaleGeneration;
                if (r.duration_ms != 0) next.duration_ms = r.duration_ms;
                const position_ms = if (header.start_position_ms != 0) header.start_position_ms else r.start_ms;
                if (header.start_position_ms == 0 and r.start_ms > 0) next.skip_frames = r.start_ms * next.rate / 1000;
                const meta = if (r.bytes) |bytes| try self.allocator.dupe(u8, bytes) else try @import("metadata.zig").wire(self.allocator, &next);
                var own_meta = true;
                errdefer if (own_meta) self.allocator.free(meta);
                self.clearQueue();
                self.stream_worker = try @import("nodes/stream_decoder.zig").Worker.create(self.allocator, next);
                self.stream_ready = true;
                owned = false;
                self.allocator.free(self.metadata);
                self.metadata = meta;
                own_meta = false;
                self.stream_duration = next.duration_ms;
                self.stream_gain = dsp.gain(r.stream_gain_db orelse 0);
                self.decoded_frames = position_ms * self.rate / 1000;
                self.sequence +%= 1;
                r.start_ms = position_ms;
                try self.resetSilence();
                self.position.store(position_ms, .release);
                self.duration.store(next.duration_ms, .release);
                self.generation.store(self.sequence, .release);
                self.index.store(-1, .release);
                self.paused.store(r.b != 0, .release);
                self.render_paused = r.b != 0;
                self.ramp = .{ .value = if (r.b != 0) 0 else 1, .target = if (r.b != 0) 0 else 1 };
                self.finished.store(false, .release);
                self.state.store(@backingInt(if (r.b != 0) State.paused else State.buffering), .release);
                if (!self.startDevice()) {
                    _ = self.stream_epoch.fetchAdd(1, .acq_rel);
                    self.stop();
                    return error.AudioDeviceUnavailable;
                }
            },
            .play_path, .play_fd => {
                var replacement = queue.Queue.init(self.allocator);
                var owns_replacement = true;
                errdefer if (owns_replacement) replacement.deinit();
                if (r.kind == .play_path) try replacement.addPath(r.path) else {
                    const fd = try decoder.duplicate(@intCast(r.a));
                    errdefer decoder.close(fd);
                    try replacement.add(.{ .fd = fd });
                }
                self.stop();
                self.clearQueue();
                self.queue.deinit();
                self.queue = replacement;
                owns_replacement = false;
                try self.startWithPause(0, r.b != 0);
            },
            .add_path => try self.queue.addPath(r.path),
            .add_fd => {
                const fd = try decoder.duplicate(@intCast(r.a));
                errdefer decoder.close(fd);
                try self.queue.add(.{ .fd = fd });
            },
            .prepare_source => {
                if (self.crossfade_ms == 0 or self.finished.load(.acquire)) return error.NoActiveCrossfade;
                const rate = self.rate;
                const following = try @import("nodes/stream_decoder.zig").Worker.openBuffered(self.allocator, r.source.?, r.a != 0, rate, 0, 1 << 20);
                self.discardFollow();
                if (r.transition_id != 0) {
                    self.clearQueue();
                    self.mix_hints = r.mix_hints;
                }
                self.follow_stream = following;
                self.follow_stream_duration = r.duration_ms;
                self.follow_transition = r.transition_id;
                self.follow_frames = 0;
                self.follow_cursor.reset(0);
            },
            .prepare_path => {
                if (self.crossfade_ms == 0 or self.finished.load(.acquire)) return error.NoActiveCrossfade;
                var successor = queue.Queue.init(self.allocator);
                errdefer successor.deinit();
                try successor.addPreparedPath(r.path, r.transition_id);
                self.discardFollow();
                self.clearQueue();
                self.queue.deinit();
                self.queue = successor;
                self.mix_hints = r.mix_hints;
            },
            .cancel_prepared => {
                if (r.transition_id == 0) return error.InvalidTransition;
                if (self.active_transition == r.transition_id) return;
                if (self.follow_transition == r.transition_id or for (self.queue.entries.items) |entry| {
                    if (entry.transition_id == r.transition_id) break true;
                } else false) {
                    self.discardFollow();
                    self.clearQueue();
                }
                r.b = 1;
            },
            .clear => {
                self.stopDevice();
                defer {
                    if (self.stream_worker == null or self.stream_ready) {
                        _ = self.startDevice();
                    }
                }
                self.discardFollow();
                self.clearQueue();
                self.stream_index = -1;
                self.index.store(-1, .release);
                const read = self.output.read.load(.acquire);
                for (0..self.output.available()) |i| self.output.data[(read +% i) & (self.output.data.len - 1)].index = -1;
            },
            .select => {
                if (r.a < 0) return error.InvalidIndex;
                try self.start(@intCast(r.a));
            },
            .move => {
                if (r.a < 0 or r.b < 0 or !self.queue.move(@intCast(r.a), @intCast(r.b))) return error.InvalidIndex;
                self.discardFollow();
                self.stopDevice();
                defer {
                    _ = self.startDevice();
                }
                const read = self.output.read.load(.acquire);
                for (0..self.output.available()) |i| {
                    const frame = &self.output.data[(read +% i) & (self.output.data.len - 1)];
                    frame.index = movedIndex(frame.index, @intCast(r.a), @intCast(r.b));
                }
                self.index.store(movedIndex(self.index.load(.acquire), @intCast(r.a), @intCast(r.b)), .release);
            },
            .next, .previous => {
                const old = self.queue.selected;
                const next = if (r.kind == .next) try self.queue.next(self.mode) else try self.queue.previous(self.mode);
                self.queue.selected = old;
                try self.start(next orelse return error.EndOfQueue);
            },
            .seek => {
                if (r.a < 0 or self.current == null) return error.InvalidSeek;
                self.stopDevice();
                defer {
                    _ = self.startDevice();
                }
                const ms: u64 = if (self.current.?.duration_ms > 0) @min(@as(u64, @intCast(r.a)), self.current.?.duration_ms) else @intCast(r.a);
                try self.current.?.seek(ms);
                self.output.reset();
                self.reset_graph.store(true, .release);
                self.pcm = &.{};
                self.pcm_offset = 0;
                self.discardFollow();
                self.resetLeadStretch();
                self.decoded_frames = ms * self.rate / 1000;
                self.position.store(ms, .release);
                try self.resetSilence();
                self.finished.store(false, .release);
            },
            .rebase => {
                if (r.a < 0 or self.stream_worker == null) return error.NotStream;
                self.stopDevice();
                defer {
                    _ = self.startDevice();
                }
                self.output.reset();
                self.pcm = &.{};
                self.pcm_offset = 0;
                self.resetLeadStretch();
                var discard: [1024]f32 = undefined;
                var remaining = self.stream_worker.?.pcm.available();
                while (remaining > 0) {
                    const n = self.stream_worker.?.pcm.pop(discard[0..@min(remaining, discard.len)]);
                    if (n == 0) break;
                    remaining -= n;
                }
                self.decoded_frames = @as(u64, @intCast(r.a)) * self.rate / 1000;
                self.position.store(@intCast(r.a), .release);
                try self.resetSilence();
            },
            .stop => self.stop(),
            .mode => {
                if (r.a < 0 or r.a > 3) return error.InvalidMode;
                self.mode = @fromBackingInt(@intCast(r.a));
                self.discardFollow();
            },
            .crossfade => {
                if (r.a < 0 or r.a > 60000) return error.InvalidDuration;
                self.setCrossfade(@intCast(r.a));
            },
            .soundstage => self.soundstage = r.a != 0,
            .mix_hints => self.mix_hints = r.mix_hints,
            .separator => {
                const slot = if (r.a == 0) &self.separator_node else &self.incoming_separator_node;
                const previous = slot.*;
                const next = if (r.separator_model) |model| try self.openSeparator(model) else null;
                slot.* = next;
                self.paired_separator = r.b != 0;
                if (previous) |old| old.release();
            },
            .gain_enabled => {
                self.gain_enabled = r.a != 0;
                self.refreshGain();
            },
            .gain_mode => {
                self.album_gain = r.a != 0;
                self.refreshGain();
            },
            .gain => {
                if (r.a < 0 or !self.queue.setGain(@intCast(r.a), r.value)) return error.InvalidIndex;
                self.refreshGain();
            },
            .silence => {
                if (!std.math.isFinite(r.value) or r.b < 0 or r.b > 60000) return error.InvalidSilence;
                self.silence_enabled = r.a != 0;
                self.silence_threshold = std.math.pow(f32, 10, std.math.clamp(r.value, -120, 0) / 20);
                self.silence_ms = @intCast(r.b);
            },
            .metadata => r.bytes = try self.allocator.dupe(u8, if (self.generation.load(.acquire) != self.sequence and self.previous_metadata.len != 0) self.previous_metadata else self.metadata),
            .shutdown => {
                self.stop();
                self.alive = false;
            },
        }
    }
    fn movedIndex(index: i32, from: i32, to: i32) i32 {
        if (index == from) return to;
        if (from < to and index > from and index <= to) return index - 1;
        if (from > to and index >= to and index < from) return index + 1;
        return index;
    }
    fn resetSilence(self: *Engine) !void {
        if (self.silence) |*filter| filter.deinit();
        self.silence = null;
        self.silence_base = self.decoded_frames;
        if (self.silence_enabled) self.silence = try dsp.Silence.init(self.allocator, self.silence_threshold, @as(usize, self.silence_ms) * self.rate / 1000, 2);
    }
    fn discardFollow(self: *Engine) void {
        if (self.follow_stream) |stream| stream.deinit();
        self.follow_stream = null;
        if (self.follow) |*follow| follow.deinit();
        self.follow = null;
        self.follow_index = null;
        self.follow_transition = 0;
        self.follow_frames = 0;
        self.follow_cursor.reset(0);
        self.follow_pcm = &.{};
        self.follow_offset = 0;
        self.automation = null;
        self.mix_started_at = null;
        self.mix_availability = 1;
        self.last_incoming = .{ 0, 0 };
        self.handoff_ready = false;
    }
    fn resetLeadStretch(self: *Engine) void {
        self.lead_stretch = false;
        self.lead_eof = null;
    }
    fn refreshGain(self: *Engine) void {
        if (self.queue.selected) |index| if (self.current) |*current| {
            self.current_gain = self.entryGain(self.queue.entries.items[index], current);
        };
        if (self.follow_index) |index| if (self.follow) |*follow| {
            self.follow_gain = self.entryGain(self.queue.entries.items[index], follow);
        };
    }
    fn worker(self: *Engine) void {
        while (self.alive) {
            if (self.request.swap(null, .acquire)) |r| {
                self.handle(r) catch |err| {
                    self.last_error.store(@intFromError(err), .release);
                    r.done.store(true, .release);
                    continue;
                };
                r.success = true;
                r.done.store(true, .release);
            }
            if (!self.alive) break;
            self.refreshGraph();
            const capacity = @min(self.output.data.len, @as(usize, self.rate) / 3 + 512);
            if ((self.current == null and self.stream_worker == null) or self.finished.load(.acquire) or self.output.available() >= capacity - 512) {
                c.fa_sleep_ms(1);
                continue;
            }
            if (self.stream_worker != null) {
                self.pumpStream() catch |err| {
                    if (self.stream_worker.?.remote != null) self.source_failed.store(true, .release);
                    self.last_error.store(@intFromError(err), .release);
                    _ = self.stream_epoch.fetchAdd(1, .acq_rel);
                    self.closeDecoders();
                    self.finished.store(true, .release);
                    self.state.store(@backingInt(State.stopped), .release);
                };
                continue;
            }
            self.pump() catch |err| {
                self.last_error.store(@intFromError(err), .release);
                self.finished.store(true, .release);
                self.closeDecoders();
            };
        }
    }
    fn refreshGraph(self: *Engine) void {
        self.render_graph.collect();
        const next = if (self.paired_separator and self.separator_node != null) self.incoming_separator_node else null;
        const lead = if (!self.paired_separator or next != null) self.separator_node else null;
        const enabled = lead != null or self.equalizer_settings.load(.acquire) != 0;
        if (enabled == self.render_eq_enabled and self.render_separator == lead and self.render_incoming_separator == next) return;
        const plan = if (next) |incoming|
            self.render_nodes.compileSeparated(self.allocator, self.rate, lead.?, incoming) catch return
        else
            self.render_nodes.compile(self.allocator, self.rate, enabled, lead) catch return;
        self.render_graph.publish(plan);
        self.render_eq_enabled = enabled;
        self.render_separator = lead;
        self.render_incoming_separator = next;
    }
    fn workerSleep() void {
        c.fa_sleep_ms(1);
    }
    fn openSeparator(self: *Engine, model: separator.Model) !*Async {
        const processor = try separator.Separator.create(self.allocator, model);
        errdefer self.allocator.destroy(processor);
        const node = try Async.create(self.allocator, processor.kernel(workerSleep), 16384, 32768);
        node.voice_target = &self.render_nodes.stems.gain[0];
        return node;
    }
    fn separatorLatency(rate: u32) usize {
        // Include space for both compiler-inserted SRC edges and their FIR lookahead.
        const delay = @import("nodes/time_stretch.zig").stem_delay_ms;
        return @as(usize, rate) * (16384 + 128) / separator.sample_rate + @as(usize, rate) * delay / 1000 + 128;
    }
    pub fn presentationClock(self: *const Engine) ?clock.Point {
        var point = self.graph_clock.read() orelse return null;
        const delay = self.outputDelay();
        point.presentation_time_ns = if (delay < 0) point.render_time_ns else c.fa_monotonic_ns() + @as(u64, @intCast(delay));
        return point;
    }
    fn pumpStream(self: *Engine) !void {
        const stream = self.stream_worker.?;
        if (self.handoff_ready) {
            if (self.generation.load(.acquire) != self.sequence) return;
            if (self.promoteFollowStream() or try self.finishRemoteTransition(stream)) return;
            self.handoff_ready = false;
        }
        if (!self.stream_ready) {
            const rate = stream.rate.load(.acquire);
            if (rate == 0) {
                if (stream.done.load(.acquire)) return error.StreamDecodeFailed;
                c.fa_sleep_ms(1);
                return;
            }
            if (self.stream_duration == 0) {
                const base = if (stream.remote.?.seek_ms == 0 and stream.duration_ms != 0) self.position.load(.acquire) else 0;
                self.stream_duration = base + stream.duration_ms;
                self.duration.store(self.stream_duration, .release);
            }
            if (stream.metadata.len > 0) {
                const meta = stream.metadata;
                stream.metadata = &.{};
                self.allocator.free(self.metadata);
                self.metadata = meta;
            }
            self.decoded_frames = self.position.load(.acquire) * rate / 1000;
            try self.resetSilence();
            if (!self.startDevice()) return error.AudioDeviceUnavailable;
            self.stream_ready = true;
        }
        if (!self.lead_stretch and self.pcm_offset >= self.pcm.len) {
            const count = stream.pcm.pop(&self.stream_buffer);
            if (count == 0) return self.endStream(stream);
            self.pcm = if (self.silence) |*filter| try filter.process(self.stream_buffer[0..count]) else self.stream_buffer[0..count];
            self.pcm_offset = 0;
        }
        const count = if (self.lead_stretch) 512 else @min(512, (self.pcm.len - self.pcm_offset) / 2);
        var records: [512]Frame = undefined;
        const gain = if (!self.gain_enabled) 1 else if (stream.remote == null) self.stream_gain else dsp.gain((if (self.album_gain) stream.album_gain_db else null) orelse stream.track_gain_db orelse 0);
        var produced: usize = 0;
        while (produced < count) : (produced += 1) {
            const sample = (try self.nextLead(stream)) orelse break;
            const transition = if (stream.remote != null) try self.readTransition(self.stream_duration * self.rate / 1000) else Transition{};
            self.advanceLead();
            records[produced] = .{ .pcm = .{ sample[0] * gain, sample[1] * gain }, .transition = transition, .media_us = self.decoded_frames * 1000000 / self.rate, .duration = self.stream_duration, .generation = self.sequence, .index = self.stream_index, .transition_id = self.active_transition };
            if (self.handoff_ready) {
                produced += 1;
                break;
            }
        }
        _ = self.output.push(records[0..produced]);
        if (produced == 0 and self.lead_stretch) {
            if (self.lead_eof != null) return self.endStream(stream);
            c.fa_sleep_ms(1);
        }
    }
    fn endStream(self: *Engine, stream: *@import("nodes/stream_decoder.zig").Worker) !void {
        if (!stream.done.load(.acquire) or stream.pcm.available() != 0) {
            c.fa_sleep_ms(1);
            return;
        }
        if (stream.failed.load(.acquire)) {
            if (stream.remote != null) self.source_failed.store(true, .release);
            self.last_error.store(@intFromError(error.StreamDecodeFailed), .release);
        } else if (stream.remote != null) {
            if (self.generation.load(.acquire) != self.sequence) {
                c.fa_sleep_ms(1);
                return;
            }
            if (self.promoteFollowStream()) return;
            if (try self.finishRemoteTransition(stream)) return;
        }
        self.finished.store(true, .release);
        stream.deinit();
        self.stream_worker = null;
    }
    fn finishRemoteTransition(self: *Engine, stream: *@import("nodes/stream_decoder.zig").Worker) !bool {
        if (self.follow == null) {
            const next = (try self.queue.peek(self.mode)) orelse return false;
            const following = self.open(self.queue.entries.items[next]) catch return false;
            self.prepareFollow(next, following);
        }
        stream.deinit();
        self.stream_worker = null;
        self.promote();
        return true;
    }
    fn pump(self: *Engine) !void {
        var records: [512]Frame = undefined;
        var count: usize = 0;
        var decode_blocks: usize = 0;
        while (count < records.len and self.current != null) {
            if (self.handoff_ready) {
                if (!try self.advanceLocalTrack(count)) break;
                continue;
            }
            if (!self.lead_stretch and self.pcm_offset >= self.pcm.len) {
                if (decode_blocks == 4) break;
                decode_blocks += 1;
                if (self.resume_pcm.len == 0) {
                    self.pcm = try self.current.?.read();
                } else {
                    self.pcm = self.resume_pcm;
                    self.resume_pcm = &.{};
                }
                self.pcm_offset = 0;
                if (self.pcm.len == 0) {
                    if (!try self.advanceLocalTrack(count)) break;
                    continue;
                }
                if (self.silence) |*silence| {
                    self.pcm = try silence.process(self.pcm);
                    if (self.pcm.len == 0) continue;
                }
            }
            const sample = (try self.nextLead(null)) orelse {
                if (!try self.advanceLocalTrack(count)) break;
                continue;
            };
            const end_frame = self.current.?.duration_ms * self.rate / 1000;
            const transition = try self.readTransition(end_frame);
            const pcm: graph.Stereo = .{ sample[0] * self.current_gain, sample[1] * self.current_gain };
            self.advanceLead();
            records[count] = .{ .pcm = pcm, .transition = transition, .media_us = self.decoded_frames * 1000000 / self.rate, .duration = self.current.?.duration_ms, .generation = self.sequence, .index = if (self.queue.selected) |index| @intCast(index) else -1, .transition_id = self.active_transition };
            count += 1;
        }
        _ = self.output.push(records[0..count]);
    }
    fn advanceLocalTrack(self: *Engine, buffered: usize) !bool {
        // Keep at most the audible track and its successor alive.
        if (self.generation.load(.acquire) != self.sequence) return false;
        if (self.follow_stream != null and buffered != 0) return false;
        if (self.promoteFollowStream()) return false;
        if (self.follow == null) {
            const next = (if (self.current.?.input == null) try self.queue.peek(self.mode) else null) orelse {
                self.finished.store(true, .release);
                return false;
            };
            self.prepareFollow(next, try self.open(self.queue.entries.items[next]));
        }
        self.promote();
        return true;
    }
    const LeadReader = struct {
        engine: *Engine,
        stream: ?*@import("nodes/stream_decoder.zig").Worker,
        pub fn readIncoming(self: *LeadReader) !?graph.Stereo {
            const e = self.engine;
            const sample = try e.readLeadRaw(self.stream) orelse return null;
            if (e.silence) |*filter| {
                if (e.lead_eof == null) {
                    e.lead_positions[@intCast(e.lead_cursor.written % e.lead_positions.len)] =
                        e.silence_base + filter.positions.items[(e.pcm_offset - 2) / 2];
                }
            }
            return sample;
        }
    };
    pub fn setSingPitch(self: *Engine, semitones: i32) bool {
        if (semitones < -6 or semitones > 6) return false;
        const ratio = @exp2(@as(f32, @floatFromInt(semitones)) / 12);
        self.sing_ratio.store(@bitCast(ratio), .release);
        return true;
    }
    fn singPitch(self: *const Engine) f32 {
        return @bitCast(self.sing_ratio.load(.acquire));
    }
    fn nextLead(self: *Engine, stream: ?*@import("nodes/stream_decoder.zig").Worker) !?graph.Stereo {
        const ratio = self.singPitch();
        const tempo_change = self.mix_started_at != null and self.automation != null and self.automation.?.outgoing_tempo.to != 1;
        if (!self.lead_stretch and (ratio != 1 or tempo_change)) {
            self.lead_cursor.resetAt(self.decoded_frames);
            self.lead_stretch = true;
        }
        if (!self.lead_stretch) return self.takeLeadSample();
        if (self.lead_eof) |end| {
            if (self.lead_cursor.position() >= end) return null;
        }
        var reader: LeadReader = .{ .engine = self, .stream = stream };
        const speed = if (tempo_change) self.automation.?.outgoingSpeed(self.decoded_frames) else 1;
        return self.lead_cursor.next(&reader, self.transitionHop(), speed, ratio);
    }
    fn takeLeadSample(self: *Engine) ?graph.Stereo {
        if (self.pcm_offset + 1 >= self.pcm.len) return null;
        const offset = self.pcm_offset;
        self.pcm_offset += 2;
        return .{ self.pcm[offset], self.pcm[offset + 1] };
    }
    fn readLeadRaw(self: *Engine, stream: ?*@import("nodes/stream_decoder.zig").Worker) !?graph.Stereo {
        if (self.takeLeadSample()) |sample| return sample;
        while (self.lead_eof == null) {
            if (stream) |worker_stream| {
                const count = worker_stream.pcm.pop(&self.stream_buffer);
                if (count == 0 and !worker_stream.done.load(.acquire)) return null;
                if (count == 0 and worker_stream.failed.load(.acquire)) return error.StreamDecodeFailed;
                self.pcm = self.stream_buffer[0..count];
            } else if (self.resume_pcm.len != 0) {
                self.pcm = self.resume_pcm;
                self.resume_pcm = &.{};
            } else {
                self.pcm = try self.current.?.read();
            }
            self.pcm_offset = 0;
            if (self.pcm.len > 0) {
                if (self.silence) |*filter| self.pcm = try filter.process(self.pcm);
                if (self.takeLeadSample()) |sample| return sample;
                continue;
            }
            self.lead_eof = self.lead_cursor.written;
        }
        // Supply bounded lookahead for interpolation at EOF, then promote
        // at the real endpoint. Temporary network starvation is never padded.
        return if (self.lead_cursor.written - self.lead_eof.? < 4096) .{ 0, 0 } else null;
    }
    fn advanceLead(self: *Engine) void {
        self.decoded_frames = if (self.lead_stretch and self.silence != null)
            self.lead_positions[@intCast((@min(self.lead_cursor.position(), self.lead_cursor.written) - 1) % self.lead_positions.len)]
            else if (self.lead_stretch) self.lead_cursor.position()
            else if (self.silence) |*filter| self.silence_base + filter.positions.items[(self.pcm_offset - 2) / 2]
            else self.decoded_frames + 1;
    }
    fn transitionHop(self: *const Engine) usize {
        return std.math.clamp(self.rate / 100, 64, 1024);
    }
    fn readTransition(self: *Engine, end_frame: u64) !Transition {
        const fade = @min(@as(u64, self.crossfade_ms) * self.rate / 1000, end_frame / 2);
        if (self.silence_enabled or fade == 0 or end_frame == 0) return .{};
        const frame = self.decoded_frames;
        const early = if (self.soundstage) @as(u64, self.rate) * 2 else 0;
        if (self.automation == null) {
            const horizon = if (self.soundstage and self.mix_hints != null)
                @max(fade, @as(u64, self.rate) * if (self.mix_hints.?[8] > 0) automix.Schedule.max_handoff_seconds else automix.Schedule.max_fade_seconds)
            else fade;
            if (frame < end_frame -| horizon -| early) return .{};
        }

        if (self.follow_stream == null and self.follow == null and self.follow_index == null) {
            if (try self.queue.peek(self.mode)) |index| {
                if (self.open(self.queue.entries.items[index]) catch null) |following| {
                    self.prepareFollow(index, following);
                } else self.follow_index = index;
            }
        }
        if (self.follow_stream == null and self.follow == null) return .{};
        if (self.follow_stream) |stream| {
            if (stream.rate.load(.acquire) != self.rate) return .{};
        }

        if (self.soundstage and self.automation == null and self.follow_frames == 0) {
            var outgoing = if (self.current) |*local| automix.Track.read(local)
                else if (self.stream_worker) |stream| stream.track else automix.Track{};
            var incoming = if (self.follow) |*local| automix.Track.read(local)
                else self.follow_stream.?.track;
            var explicit: ?automix.Schedule = null;
            if (self.mix_hints) |hints| {
                outgoing = outgoing.withAnalysis(hints[0..4]);
                incoming = incoming.withAnalysis(hints[4..8]);
                if (hints[3] >= 0 and hints[7] >= 0 and hints[8] > 0) {
                    explicit = automix.Schedule.handoff(self.rate, end_frame, @intCast(hints[3]), @intCast(hints[8]), @intCast(hints[7]));
                }
            }
            // Separation changes the gain envelopes, never the selected media positions.
            const plan = explicit orelse automix.Schedule.plan(self.rate, end_frame, fade, outgoing, incoming);
            const missing = self.render_separator == null or self.render_incoming_separator == null;
            self.mix_fallback.store(if (missing and self.mix_hints != null and plan.end - plan.start > self.rate and
                !automix.MixStyle.read(self.mix_hints.?[9]).usesOriginalPcm())
                .unavailable_stems
            else if (self.mix_hints != null and self.mix_hints.?[8] > 0 and explicit == null)
                .invalid_schedule
            else
                .none, .monotonic);
            self.executed_span_ms.store(0, .monotonic);
            self.automation = plan;
            self.follow_cursor.reset(plan.incoming_offset);
        }
        if (self.automation) |*plan| {
            const selected_style = if (self.mix_hints) |hints| automix.MixStyle.read(hints[9]) else .blend;
            const paired = self.render_separator != null and self.render_incoming_separator != null;
            const stems_requested = paired and self.mix_hints != null and plan.end - plan.start > self.rate and !selected_style.usesOriginalPcm();
            const warmup = frame + self.rate / 2 >= plan.start;
            if (!self.follow_cursor.prime(self) or frame < plan.start) return .{ .stems = stems_requested and warmup };
            if (self.mix_started_at == null) {
                if (end_frame -| frame < self.rate / 40) return .{};
                if (!plan.early and plan.end -| frame < self.rate / 40) return .{};
                if (self.follow_stream) |stream| {
                    // Leave room for a producer block. Waiting for a completely
                    // full ring can stall a producer that writes whole blocks.
                    const reserve = @as(u64, self.rate) * 3 / 4;
                    const buffered_frames = @min(stream.pcm.data.len / 2 * 3 / 4, reserve,
                        if (plan.early) (plan.end -| frame) + self.rate / 8 else plan.end -| frame);
                    if (!stream.done.load(.acquire) and stream.pcm.available() / 2 < buffered_frames) return .{};
                }
            }
            const sample = try self.follow_cursor.next(self, self.transitionHop(), plan.incomingSpeed(frame), plan.pitch.at(frame) * self.singPitch());
            if (self.mix_started_at == null) {
                if (sample == null) return .{};
                if (plan.recoverLate(frame, end_frame, self.rate)) self.mix_fallback.store(.late_source, .monotonic);
                self.executed_span_ms.store(@intCast((plan.end - frame) * 1000 / self.rate), .monotonic);
                self.mix_started_at = frame;
            }
            const mix_start = self.mix_started_at.?;
            const progress = @as(f32, @floatFromInt(@min(frame - mix_start, plan.end - mix_start))) /
                @as(f32, @floatFromInt(plan.end - mix_start));
            const late = plan.recovered;
            const stems = stems_requested and plan.end - mix_start > self.rate and !late;
            // A recovered start no longer lines up the matched beats.
            const aligned = selected_style == .matched and !late;
            const style = if (plan.early and (stems or selected_style == .quiet_intro or aligned)) selected_style else .blend;
            if (frame == mix_start) self.executed_style.store(style, .monotonic);
            const seconds = @as(f32, @floatFromInt(plan.end - mix_start)) / @as(f32, @floatFromInt(self.rate));
            const loop_ms: i32 = if (style == .drum_loop)
                std.math.clamp(self.mix_hints.?[6], 180, 1200)
            else if (stems and plan.early and automix.VocalWindow.read(self.mix_hints.?) != null)
                -1
            else
                0;
            const window = if (plan.early and self.mix_hints != null)
                automix.VocalWindow.read(self.mix_hints.?)
            else
                null;
            // A dry mix cannot independently expose the two vocals. Bias the
            // full-track fade towards the planned gap between syllables.
            const mix_progress = if (!stems and window != null and !late)
                automix.VocalWindow.dryProgress(progress, window.?.at(progress))
            else
                style.mixProgress(progress, seconds);
            const voice = (window orelse automix.VocalWindow{ .start = 0.35, .end = 0.65 }).at(progress);
            const fade_step = 1 / (@as(f32, @floatFromInt(self.rate)) * 0.012);
            if (sample) |pcm| {
                const gain = self.transitionGain();
                self.follow_frames += 1;
                self.last_incoming = .{ pcm[0] * gain, pcm[1] * gain };
                self.mix_availability = @min(1, self.mix_availability + fade_step);
            } else {
                if (self.mix_availability >= 1 or (self.mix_availability > 0 and self.mix_availability <= fade_step)) self.mix_fallback.store(.buffer_starved, .monotonic);
                self.mix_availability = @max(0, self.mix_availability - fade_step);
                return .{
                    .incoming = .{ self.last_incoming[0] * self.mix_availability, self.last_incoming[1] * self.mix_availability },
                    .mix = mix_progress * self.mix_availability,
                    .soundstage = self.soundstage,
                    .stems = stems,
                    .voice_mix = voice * self.mix_availability,
                    .bed_mix = transitionBed(window, plan.end - mix_start, self.rate, progress * self.mix_availability),
                    .style = @intFromEnum(style) * automix.MixStyle.stride,
                    .drum_loop_ms = loop_ms,
                };
            }
            self.handoff_ready = plan.early and frame >= plan.end and self.mix_availability >= 1;
            const ratio = if (self.mix_hints) |hints| hints[9] else 0;
            const timing = if (stems)
                automix.accompanimentTiming(ratio, plan.end - mix_start, self.rate, progress)
            else
                .{ 0, 0 };
            return .{
                .incoming = self.last_incoming,
                .mix = mix_progress * self.mix_availability,
                .soundstage = self.soundstage,
                .stems = stems,
                .timing = timing,
                .voice_mix = voice * self.mix_availability,
                .bed_mix = transitionBed(window, plan.end - mix_start, self.rate, progress * self.mix_availability),
                .style = @intFromEnum(style) * automix.MixStyle.stride,
                .drum_loop_ms = loop_ms,
            };
        }
        if (frame < end_frame - fade) return .{};
        const sample = try self.follow_cursor.next(self, self.transitionHop(), 1, self.singPitch()) orelse return .{};
        const gain = self.transitionGain();
        const t = @as(f32, @floatFromInt(@min(self.follow_frames, fade))) / @as(f32, @floatFromInt(fade));
        self.follow_frames += 1;
        return .{ .incoming = .{ sample[0] * gain, sample[1] * gain }, .mix = t, .soundstage = self.soundstage };
    }
    pub fn readIncoming(self: *Engine) !?graph.Stereo {
        if (self.follow_stream) |stream| {
            if (stream.pcm.available() < 2) return null;
            var incoming: graph.Stereo = undefined;
            _ = stream.pcm.pop(&incoming);
            return incoming;
        }
        const follow = if (self.follow) |*decoder_input| decoder_input else return null;
        if (self.follow_offset >= self.follow_pcm.len) {
            self.follow_pcm = follow.read() catch return null;
            self.follow_offset = 0;
        }
        if (self.follow_offset + 1 >= self.follow_pcm.len) return null;
        const offset = self.follow_offset;
        self.follow_offset += 2;
        return .{ self.follow_pcm[offset], self.follow_pcm[offset + 1] };
    }
    pub fn skipIncoming(self: *Engine, frames: usize) usize {
        if (self.follow_stream) |stream| return stream.pcm.discard(frames * 2) / 2;
        const follow = if (self.follow) |*input| input else return 0;
        var skipped: usize = 0;
        while (skipped < frames) {
            if (self.follow_offset >= self.follow_pcm.len) {
                self.follow_pcm = follow.read() catch break;
                self.follow_offset = 0;
            }
            const available = (self.follow_pcm.len - self.follow_offset) / 2;
            if (available == 0) break;
            const count = @min(available, frames - skipped);
            self.follow_offset += count * 2;
            skipped += count;
        }
        return skipped;
    }
    fn transitionGain(self: *const Engine) f32 {
        return if (self.follow_stream) |stream| self.remoteGain(stream) else self.follow_gain;
    }
    fn transitionPosition(self: *const Engine) u64 {
        return @min(self.follow_cursor.handoffPosition(), self.follow_cursor.written);
    }
    fn remoteGain(self: *const Engine, stream: *const @import("nodes/stream_decoder.zig").Worker) f32 {
        if (!self.gain_enabled) return 1;
        const db = if (self.album_gain) stream.album_gain_db orelse stream.track_gain_db else stream.track_gain_db;
        return dsp.gain(db orelse 0);
    }
    fn promoteFollowStream(self: *Engine) bool {
        const next = self.follow_stream orelse return false;
        if (next.rate.load(.acquire) != self.rate or (next.pcm.available() == 0 and (self.follow_frames == 0 or next.done.load(.acquire)))) {
            self.discardFollow();
            return false;
        }
        const position = self.transitionPosition();
        const id = self.follow_transition;
        const cached = self.follow_cursor.takeLookahead(&self.promoted_pcm);
        const duration = if (self.follow_stream_duration != 0) self.follow_stream_duration else next.duration_ms;
        self.follow_stream = null;
        self.closeDecoders();
        self.mix_hints = null;
        self.stream_worker = next;
        self.active_transition = id;
        self.stream_ready = true;
        self.stream_index = 0;
        self.stream_duration = duration;
        self.decoded_frames = position;
        self.pcm = self.promoted_pcm[0..cached];
        self.pcm_offset = 0;
        self.sequence +%= 1;
        self.allocator.free(self.previous_metadata);
        self.previous_metadata = self.metadata;
        self.metadata = next.metadata;
        next.metadata = &.{};
        self.resetSilence() catch {};
        return true;
    }
    fn prepareFollow(self: *Engine, index: usize, following: decoder.Decoder) void {
        self.follow = following;
        self.follow_index = index;
        self.follow_transition = self.queue.entries.items[index].transition_id;
        self.follow_frames = 0;
        self.follow_cursor.reset(0);
        self.follow_offset = 0;
        self.follow_pcm = &.{};
        self.follow_gain = self.entryGain(self.queue.entries.items[index], &self.follow.?);
    }
    fn promote(self: *Engine) void {
        if (self.current) |*current| current.deinit();
        self.current = self.follow;
        self.follow = null;
        self.active_transition = self.follow_transition;
        self.follow_transition = 0;
        self.queue.commit(self.follow_index.?, self.mode);
        self.follow_index = null;
        self.current_gain = self.follow_gain;
        const meta = @import("metadata.zig").wire(self.allocator, &self.current.?) catch null;
        if (meta) |bytes| {
            self.allocator.free(self.previous_metadata);
            self.previous_metadata = self.metadata;
            self.metadata = bytes;
        }
        if (self.automation != null or self.follow_cursor.previous != null or self.follow_cursor.grain != null) {
            const cached = self.follow_cursor.takeLookahead(&self.promoted_pcm);
            self.pcm = self.promoted_pcm[0..cached];
            self.pcm_offset = 0;
            self.resume_pcm = self.follow_pcm[self.follow_offset..];
        } else {
            self.pcm = self.follow_pcm;
            self.pcm_offset = self.follow_offset;
        }
        self.decoded_frames = self.transitionPosition();
        self.automation = null;
        self.mix_started_at = null;
        self.mix_availability = 1;
        self.last_incoming = .{ 0, 0 };
        self.handoff_ready = false;
        self.follow_frames = 0;
        self.follow_cursor.reset(0);
        self.mix_hints = null;
        self.resetLeadStretch();
        self.sequence +%= 1;
        self.resetSilence() catch {};
        self.follow_pcm = &.{};
        self.follow_offset = 0;
    }
    fn renderCallback(context: ?*anyopaque, samples: [*c]f32, frames: u32) callconv(.c) void {
        const self: *Engine = @ptrCast(@alignCast(context.?));
        self.render(samples[0 .. @as(usize, frames) * 2]);
    }
    pub fn render(self: *Engine, samples: []f32) void {
        const rate = self.rate;
        self.spectrum.clock_ms = @truncate(c.fa_monotonic_ns() / 1000000);
        self.spectrum.configureRate(rate);
        @memset(samples, 0);
        const deadline = self.resume_at.load(.acquire);
        if (deadline != 0 and c.fa_monotonic_ns() >= deadline) {
            self.resume_at.store(0, .release);
            self.paused.store(false, .release);
        }
        const paused = self.paused.load(.acquire);
        if (paused != self.render_paused) {
            self.ramp.set(if (paused) 0 else 1, rate / 10);
            self.render_paused = paused;
        }
        const spectrum_active = !paused and self.output.available() > 0;
        const visual_active = spectrum_active and self.spectrum.visual.begin(self.spectrum.clock_ms);
        if (spectrum_active != self.spectrum_active) {
            self.spectrum.reset();
            self.spectrum_active = spectrum_active;
        }
        var energy: f64 = 0;
        var missing = false;
        var cursor: usize = 0;
        while (cursor < samples.len / 2) {
            const frames: usize = @min(graph.block_frames, samples.len / 2 - cursor);
            const plan = self.render_graph.atBlockBoundary();
            const changed = self.last_render_plan != plan;
            self.last_render_plan = plan;
            const reset = self.reset_graph.swap(false, .acq_rel) or self.graph_latency != plan.latency or
                (changed and plan.latency != 0);
            if (reset) {
                self.graph_latency = plan.latency;
                self.graph_floor = self.graph_frame;
                self.graph_audible_until = self.graph_frame;
                plan.resetDelays();
            }
            var outgoing: [graph.block_frames]graph.Stereo = @splat(.{ 0, 0 });
            var incoming: [graph.block_frames]graph.Stereo = @splat(.{ 0, 0 });
            var controls: [graph.block_frames]graph.Stereo = undefined;
            var flags: [graph.block_frames]graph.Stereo = @splat(.{ 0, 0 });
            var timing: [graph.block_frames]graph.Stereo = @splat(.{ 0, 0 });
            var volume: [graph.block_frames]graph.Stereo = undefined;
            var styles: [graph.block_frames]graph.Stereo = @splat(.{ 0, 0 });
            var source: [graph.block_frames]?MetadataFrame = @splat(null);
            flags[0][0] = @floatFromInt(@intFromBool(reset));
            for (0..frames) |i| {
                const gain = self.ramp.next();
                volume[i] = .{ gain, 0 };
                controls[i] = .{ -1, 0 };
                if (paused and gain == 0) continue;
                var frame: [1]Frame = undefined;
                if (self.output.pop(&frame) == 0) {
                    missing = true;
                    continue;
                }
                const f = frame[0];
                outgoing[i] = f.pcm;
                incoming[i] = f.transition.incoming;
                controls[i] = .{ f.transition.mix, f.transition.bed_mix };
                flags[i][1] = if (f.transition.stems) 2 + f.transition.voice_mix else if (f.transition.soundstage) 1 else 0;
                timing[i] = f.transition.timing;
                styles[i] = .{ @floatFromInt(f.transition.style), @floatFromInt(f.transition.drum_loop_ms) };
                source[i] = .{ .media_us = f.media_us, .duration_ms = f.duration, .epoch = f.generation, .index = f.index, .transition_id = f.transition_id };
                self.graph_audible_until = self.graph_frame + i + plan.latency + 1;
            }
            const out: []graph.Stereo = @ptrCast(samples[cursor * 2 ..][0 .. frames * 2]);
            plan.pull(self.graph_frame, frames, &.{ &outgoing, &incoming, &controls, &flags, &timing, &volume, &styles }, &.{out});
            var point: ?clock.Point = null;
            var transition_id: u64 = 0;
            for (out, source[0..frames], 0..) |pcm, f, i| {
                const at = self.graph_frame + i;
                const presented = self.delayMetadata(at, plan.latency, f);
                if (presented) |frame| {
                    if (frame.epoch != self.spectrum_generation) {
                        self.spectrum.reset();
                        self.spectrum_generation = frame.epoch;
                    }
                    self.position.store(frame.media_us / 1000, .release);
                    self.duration.store(frame.duration_ms, .release);
                    self.generation.store(frame.epoch, .release);
                    self.index.store(frame.index, .release);
                    transition_id = frame.transition_id;
                    point = .{
                        .media_time_us = frame.media_us,
                        .graph_frame = at,
                        .render_time_ns = 0,
                        .generation = frame.epoch,
                        .sample_rate = rate,
                        .latency_frames = @intCast(plan.latency),
                    };
                }
                if (visual_active) self.spectrum.visual.capture(pcm[0], pcm[1], rate, self.spectrum.clock_ms);
                if (spectrum_active) self.spectrum.consume(pcm[0], pcm[1]);
                energy += pcm[0] * pcm[0] + pcm[1] * pcm[1];
            }
            if (point) |*last| {
                last.render_time_ns = c.fa_monotonic_ns();
                self.graph_clock.publish(last.*);
                if (self.presented_transition.load(.monotonic) != transition_id) self.presented_transition.store(transition_id, .release);
            }
            self.graph_frame += frames;
            cursor += frames;
        }
        self.rms.store(@bitCast(@as(f32, @floatCast(@sqrt(energy / @as(f64, @floatFromInt(@max(samples.len, 1))))))), .release);
        if (missing and !self.finished.load(.acquire)) _ = self.underruns.fetchAdd(1, .monotonic);
        const state: State = if (paused) .paused else if (self.finished.load(.acquire) and self.output.available() == 0 and self.graph_frame >= self.graph_audible_until) .stopped else if (missing) .buffering else .playing;
        self.state.store(@backingInt(state), .release);
    }

    fn delayMetadata(self: *Engine, at: u64, latency: usize, frame: ?MetadataFrame) ?MetadataFrame {
        if (latency == 0) return frame;
        self.graph_history[@intCast(at % self.graph_history.len)] = .{ .at = at, .frame = frame };
        if (at < self.graph_floor + latency) return null;
        const expected = at - latency;
        const previous = self.graph_history[@intCast(expected % self.graph_history.len)];
        return if (previous.at == expected) previous.frame else null;
    }
};

fn transitionBed(window: ?automix.VocalWindow, frames: u64, rate: u32, progress: f32) f32 {
    if (window) |vocal| {
        const tail_frames = (1 - vocal.end) * @as(f32, @floatFromInt(frames));
        if (tail_frames >= @as(f32, @floatFromInt(rate)) * 0.6) return vocal.bedAt(progress);
    }
    return dsp.smoothProgress(progress);
}
