pub const SceneSignal = enum(u8) { pcm, objects, ambisonics };
pub const RenderRoute = enum(u8) { pcm, pcm_headphones, scene_speakers, scene_headphones };
pub const MixFallback = enum(u8) { none, unavailable_stems, invalid_schedule, late_source, buffer_starved, incompatible_pipeline };
const std = @import("std");
const decoder = @import("nodes/decoder.zig");
const c = decoder.c;
const dsp = @import("nodes/dsp.zig");
const queue = @import("queue.zig");
const Ring = @import("ring.zig").Ring;
const Wake = @import("wake.zig").Wake;
const engine_control = @import("engine_control.zig");
const control_io = std.Io.Threaded.global_single_threaded.io();
// Desktop and manual-render hosts keep their existing transport policy.
const ios_host_session = @import("builtin").os.tag == .ios;
extern fn fa_ios_audio_route_epoch() callconv(.c) u64;
extern fn fa_ios_log_worker_stage(stage: c_int, reason: [*:0]const u8) callconv(.c) void;
const park_native_output = @import("builtin").abi == .android or ios_host_session;
const device_resume_lead_ns = 80 * std.time.ns_per_ms;
const graph = @import("graph/graph.zig");
const PlaybackNodes = @import("nodes/playback.zig").PlaybackNodes;
const backend = @import("output/backend.zig");
const output_sink = @import("output/sink.zig");
const OutputStage = @import("output/stage.zig").Stage;
const channel_bed = @import("spatial/channel_bed.zig");
const wide_playback = @import("nodes/wide_playback.zig");
const max_channels = @import("graph/format.zig").max_channels;
const hrtf = @import("spatial/hrtf.zig");
const room = @import("spatial/room_tail.zig");
const program_presentation = @import("nodes/program_presentation.zig");
const binaural = @import("spatial/binaural.zig");
const PeakGuard = @import("spatial/peak_guard.zig").PeakGuard;
const PoseTime = @import("spatial/head_pose.zig").RenderTime;
const scenes = @import("spatial/scene_session.zig");
const JocAsset = @import("decode/eac3_joc/tables.zig").Asset;
const stream_decoder = @import("nodes/stream_decoder.zig");
const StreamWorker = stream_decoder.Worker;
const SourcePermit = stream_decoder.RetirementPermit;

const HeadphoneFilter = struct {
    bank: hrtf.Bank,
    pcm_bank: ?*hrtf.Bank = null,
    program_state: program_presentation.State = undefined,
    custom_hrir: bool = false,
    android_prewarmed: bool = false,

    const Source = union(enum) { measured: []const u8, builtin };

    fn create(self: *Engine, source: Source, fixed_pose: bool) !*HeadphoneFilter {
        const a = self.allocator;
        const filter = try a.create(HeadphoneFilter);
        errdefer a.destroy(filter);
        filter.* = .{
            .custom_hrir = source == .measured,
            .bank = switch (source) {
                .measured => |bytes| try hrtf.Bank.load(a, bytes),
                .builtin => try hrtf.Bank.builtin(a, self.rate),
            },
        };
        errdefer filter.bank.deinit(a);
        if (filter.bank.sample_rate != self.rate) {
            const adapted = try a.create(hrtf.Bank);
            errdefer a.destroy(adapted);
            adapted.* = try @import("spatial/post_rate.zig").convertBankWithPolicy(a, &filter.bank, self.rate, !filter.custom_hrir);
            filter.pcm_bank = adapted;
        }
        errdefer if (filter.pcm_bank) |adapted| {
            adapted.deinit(a);
            a.destroy(adapted);
        };
        filter.program_state = try program_presentation.State.init(a, self.programLayout(), self.rate, filter.pcm_bank orelse &filter.bank, if (fixed_pose) null else &self.head_pose.provider, &self.room_strength);
        return filter;
    }

    fn prepareProgram(self: *const HeadphoneFilter, engine: *Engine, layout: graph.Layout, fixed_pose: bool) !program_presentation.State {
        return program_presentation.State.init(engine.allocator, layout, engine.rate, self.pcm_bank orelse &self.bank, if (fixed_pose) null else &engine.head_pose.provider, &engine.room_strength);
    }

    // Called only with the device quiesced; the bank remains stable for
    // Scene borrowers. Prepare every replacement before committing any.
    fn swapProgram(self: *HeadphoneFilter, engine: *Engine, next: program_presentation.State) void {
        self.program_state.deinit(engine.allocator);
        self.program_state = next;
    }

    fn destroy(self: *HeadphoneFilter, a: std.mem.Allocator) void {
        self.program_state.deinit(a);
        if (self.pcm_bank) |adapted| {
            adapted.deinit(a);
            a.destroy(adapted);
        }
        self.bank.deinit(a);
        a.destroy(self);
    }
};
const clock = @import("graph/clock.zig");
const spectrum_node = @import("nodes/spectrum.zig");
const Async = @import("graph/async.zig").Async;
const automix = @import("transition/automix.zig");
const separator = @import("nodes/separation.zig");
const Overlap = struct {
    incoming_us: u64 = 0,
    next_transition_id: u64 = 0,
    progress: f32 = 0,
    mode: u32 = 0,
};
const AdaptedEdge = struct {
    signal: SceneSignal,
    guard: bool,
    // An authored lane's producer chooses its native presentation or the
    // existing neutral DSP feed. Neither may be reinterpreted as virtual
    // stereo. This records the output contract, not whether it is "wet".
    preserved_lanes: [2]bool,
};
const MetadataFrame = struct { media_us: u64, duration_ms: u64, epoch: u64, index: i32, transition_id: u64, overlap: Overlap, incoming_identity: u32 = 0, adapted: ?AdaptedEdge = null };
const CallbackStamp = struct {
    render_ns: u64,
    queue_ns: ?u64,
    first_graph_frame: u64,
    rate: u32,

    fn queuedAt(self: CallbackStamp, frame: u64) ?u64 {
        return if (self.queue_ns) |ns| ns +| (@as(u64, @intCast(@as(u128, frame -| self.first_graph_frame) * std.time.ns_per_s / self.rate))) else null;
    }

    fn at(self: CallbackStamp, frame: u64) u64 {
        return self.queuedAt(frame) orelse self.render_ns;
    }

    fn poseAt(self: CallbackStamp, frame: u64) PoseTime {
        return if (self.queuedAt(frame)) |ns| .{ .projected = ns } else .{ .observed = self.render_ns };
    }
};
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
    overlap: Overlap = .{},
};
const Frame = struct {
    pcm: graph.Stereo,
    transition: Transition,
    media_us: u64,
    duration: u64,
    generation: u64,
    index: i32,
    transition_id: u64,
    adapted: ?AdaptedEdge = null,
    lead_identity: u32 = 0,
    incoming_identity: u32 = 0,
    wide_voice_frame: u64 = 0,
    wide_voice_mask: u2 = 0,
};
const WideVoiceMix = struct {
    last: u64 = 0,
    gain: f32 = 1,
    valid: f32 = 0,
    tail: graph.Stereo = @splat(0),

    fn apply(self: *WideVoiceMix, pcm: []f32, fronts: [2]usize, voice: ?graph.Stereo, gain: f32, frame: u64) void {
        if (frame != self.last + 1) self.* = .{};
        self.last = frame;
        if (voice == null and self.valid == 0) return;
        const step = 1 / (@as(f32, separator.sample_rate) * 0.025);
        self.gain += std.math.clamp(gain - self.gain, -step, step);
        if (voice) |vocal| {
            self.valid = @min(1, self.valid + step);
            for (&self.tail, vocal) |*d, v| {
                const wet = v * (self.gain - 1) * self.valid;
                d.* = if (std.math.isFinite(wet)) wet else 0;
            }
        } else {
            self.valid = @max(0, self.valid - 1 / (@as(f32, separator.sample_rate) * 0.002));
            for (&self.tail) |*d| d.* *= self.valid;
        }
        var wet_gain: f32 = 1;
        for (fronts, self.tail) |ch, delta| {
            const ceiling = @max(0.995, @abs(pcm[ch]));
            const headroom = if (delta > 0) ceiling - pcm[ch] else ceiling + pcm[ch];
            if (@abs(delta) > headroom) wet_gain = @min(wet_gain, headroom / @abs(delta));
        }
        for (fronts, self.tail) |ch, delta| if (delta != 0) {
            pcm[ch] += delta * wet_gain;
        };
    }
};

pub const DefaultRate = 48000;
pub const State = enum(u32) { stopped, playing, paused, buffering };

/// Versioned iOS-only C snapshot; see foundation_audio_ios.h.
pub const IosTransportStatus = extern struct {
    playback: Status,
    media_revision: u64,
    state: u32,
    flags: u32,

    const media_ready = @as(u32, 1) << 0;
    const presentation_ready = @as(u32, 1) << 1;
    const output_quiescent = @as(u32, 1) << 2;
    const source_failed = @as(u32, 1) << 3;
    const remote_range = @as(u32, 1) << 4;
    const remote_sequential = @as(u32, 1) << 5;
    const local_reopen = @as(u32, 1) << 6;
};
pub const IosPresentedTransition = extern struct {
    transition_id: u64,
    media_revision: u64,
    point: clock.Point,
    device_clock: u32,
    reserved: u32 = 0,
};
pub const IosPausedSeekPoint = extern struct {
    media_revision: u64,
    generation: u64,
    requested_ms: u64,
    decoded_position_us: u64,
};
pub const IosTransitionState = enum(u32) { unknown, prepared, withdrawing, withdrawn, committed };
const IosTransitionLease = struct {
    media_revision: u64 = 0,
    id: u64 = 0,
    phase: IosTransitionState = .unknown,
};
pub const Status = extern struct { position_ms: u64, duration_ms: u64, paused: u32, speed: f32, generation: u64 };
pub const DeviceFactory = struct {
    open: backend.Open,
    automatic: *const fn (backend.Render, *anyopaque, u32) anyerror!backend.Device,
    configured: *const fn (backend.Render, *anyopaque, backend.Requested) anyerror!backend.Device,
};

const StoredRoute = struct {
    channels: usize,
    never_spatialize: bool,
    channel_map: [backend.max_output_channels]backend.Channel = @splat(.unknown),

    fn init(requested: backend.Requested, rate: u32) !StoredRoute {
        if (!backend.validMap(requested.channel_map)) return error.InvalidOutputLayout;
        if (requested.sample_rate != 0 and requested.sample_rate != rate) return error.IncompatibleCallbackRate;
        var config: StoredRoute = .{ .channels = requested.channel_map.len, .never_spatialize = requested.never_spatialize };
        @memcpy(config.channel_map[0..config.channels], requested.channel_map);
        return config;
    }

    fn forRate(self: *const StoredRoute, rate: u32) backend.Requested {
        return .{ .sample_rate = rate, .channel_map = self.channel_map[0..self.channels], .never_spatialize = self.never_spatialize };
    }
};

pub const Request = struct {
    kind: enum { play_path, play_fd, play_source, add_path, add_fd, prepare_path, prepare_source, cancel_prepared, ios_transition_control, clear, select, move, seek, next, previous, stop, mode, crossfade, soundstage, mix_hints, separator, ios_separator_pair, gain_enabled, gain_mode, gain, silence, metadata, output_route, suspend_ios_output, headphone_hrir, desktop_headphones, ios_headphones, joc_asset, separator_stats, shutdown },
    path: [:0]const u8 = "",
    a: i64 = 0,
    b: i64 = 0,
    value: f32 = 0,
    success: bool = false,
    bytes: ?[]u8 = null,
    transition_id: u64 = 0,
    media_revision: u64 = 0,
    duration_ms: u64 = 0,
    start_ms: u64 = 0,
    source: ?@import("audio_source.zig").Source = null,
    retained_source: bool = false,
    ios_local_source: bool = false,
    seek_ms: u64 = 0,
    separator_model: ?separator.Model = null,
    separator_incoming_model: ?separator.Model = null,
    separator_stats: ?*@import("graph/async.zig").Stats = null,
    output_route: ?backend.Requested = null,
    headphone_hrir: ?HeadphoneFilter.Source = null,
    prewarm_android_hrir: bool = false,
    joc_asset: ?[]const u8 = null,
    mix_hints: ?[10]i32 = null,
    done: std.atomic.Value(bool) = .init(false),
};

/// The worker owns the queue, decoders and DSP. Render owns only its ramp and
/// consumes fixed-size PCM records. Neither locks nor allocations occur there.
pub const Engine = struct {
    allocator: std.mem.Allocator,
    output: Ring(Frame),
    device: ?backend.Device = null,
    device_lock: std.Io.Mutex = .init,
    callback_pcm: output_sink.Mapper = undefined,
    compatibility_pcm: output_sink.Mapper = undefined,
    wide: ?*wide_playback.Program = null,
    wide_model_ready: std.atomic.Value(bool) = .init(false),
    wide_active: std.atomic.Value(bool) = .init(false),
    scene: ?*scenes.Session = null,
    audible_scene: std.atomic.Value(?*scenes.Session) = .init(null),
    scene_wait_for_pcm: std.atomic.Value(bool) = .init(false),
    scene_drained: std.atomic.Value(bool) = .init(false),
    scene_exit_to_pcm: std.atomic.Value(bool) = .init(false),
    current_authored_stem: std.atomic.Value(bool) = .init(false),
    render_route: std.atomic.Value(RenderRoute) = .init(.pcm),
    rendered_edge: ?AdaptedEdge = null,
    scene_signal: std.atomic.Value(SceneSignal) = .init(.pcm),
    scene_buffered_slots: std.atomic.Value(usize) = .init(0),
    // Decoder-side graph edges. A session is owned either here or by the
    // callback, never both. The worker alone reads the playback plan contract.
    lead_edge: ?*scenes.Session = null,
    next_edge: ?*scenes.Session = null,
    neutral_inputs: std.StaticBitSet(graph.max_ports) = .empty,
    local_scene_candidate: ?StreamWorker.SceneCandidate = null,
    scene_duration: @import("atomic.zig").U64 = .init(0),
    device_factory: ?DeviceFactory = null,
    preferred_route: ?StoredRoute = null,
    room_strength: room.Strength = .{},
    headphone: ?*HeadphoneFilter = null,
    // Published only once on the control worker, never reclaimed until the
    // device, renderer and borrowed scene banks have all been retired.
    desktop_headphone: std.atomic.Value(?*HeadphoneFilter) = .init(null),
    desktop_spatial_requested: bool = false, // control worker only
    desktop_spatial_gate: std.atomic.Value(bool) = .init(false),
    // A speculative replacement may prime its callback before start()
    // succeeds. Do not let it inherit the old device's pose authorization.
    headphone_route_suspended: std.atomic.Value(bool) = .init(false),
    ios_headphone_epoch: @import("atomic.zig").U64 = .init(0),
    ios_headphone_mode: u32 = 0, // engine-control worker only
    callback_output: *OutputStage = undefined,
    compatibility_output: *OutputStage = undefined,
    headphone_output: *OutputStage = undefined,
    headphone_discontinuity: std.atomic.Value(bool) = .init(true),
    output_delay_value: @import("atomic.zig").U64 = .init(0),
    output_delay_at: @import("atomic.zig").U64 = .init(0),
    device_running: bool = false, // control worker only
    // A render acknowledgement can stop output, but only the worker touches
    // the backend. A deadline includes the audio already queued by the device.
    device_park_at: @import("atomic.zig").U64 = .init(0),
    device_pause_fallback_at: u64 = 0,
    device_resume_at: u64 = 0,
    device_preroll_seen: u64 = 0,
    device_resume_failures: u8 = 0,
    route_seen: u32 = 0,
    route_retry_generation: u32 = 0,
    route_retry_count: u8 = 0,
    route_retry_at_ns: u64 = 0,
    route_epoch: u32 = 1,
    joc_asset: ?*JocAsset = null,
    last_route_error: std.atomic.Value(u32) = .init(0),
    rate: u32 = DefaultRate,
    render_nodes: PlaybackNodes = undefined,
    render_graph: graph.Live = undefined,
    render_eq_enabled: bool = false,
    graph_frame: u64 = 0,
    render_input_generation: u64 = 0,
    graph_clock: clock.Clock = .{},
    reset_graph: std.atomic.Value(bool) = .init(true),
    graph_floor: u64 = 0,
    graph_latency: usize = 0,
    last_render_plan: ?*graph.Plan = null,
    graph_history: []History = &.{},
    graph_audible_until: u64 = 0,
    head_pose: @import("spatial/pose_session.zig").Session = .{},
    separator_node: ?*Async = null,
    incoming_separator_node: ?*Async = null,
    // Wide-device, verified original FL/FR PCM only. Binding is stable
    // until destroy so an ongoing callback never borrows freed context.
    wide_voices: [2]std.atomic.Value(?*Async) = @splat(.init(null)),
    wide_voice_enabled: [2]std.atomic.Value(bool) = @splat(.init(false)),
    wide_voice_source_eligible: std.atomic.Value(bool) = .init(false),
    wide_pitch_source_eligible: std.atomic.Value(bool) = .init(false),
    wide_lead_pitch: WidePitchLane = .{},
    wide_follow_pitch: WidePitchLane = .{},
    wide_voice_next_frame: u64 = 1,
    wide_voice_generation: u64 = 0,
    wide_voice_sent: u64 = 0,
    wide_voice_mix: [2]WideVoiceMix = @splat(.{}),
    stereo_latency_ms: std.atomic.Value(u32) = .init(0),
    paired_separator: bool = false,
    ios_separator_bound: std.atomic.Value(bool) = .init(false),
    ios_separator_graph: std.atomic.Value(bool) = .init(false),
    render_separator: ?*Async = null,
    render_incoming_separator: ?*Async = null,
    keep_paired_program: bool = false,
    thread: ?std.Thread = null,
    request: std.atomic.Value(?*Request) = .init(null),
    work_ready: Wake,
    request_done: Wake,
    api_mutex: std.Io.Mutex = .init,
    api_busy: std.atomic.Value(bool) = .init(false),
    api_lifetime: engine_control.Admission = .{},
    // Only manual-render hosts share this guard with control. Device callbacks
    // already quiesce through stopDevice(); never take this mutex on RT output.
    headless: bool = false,
    manual_render_lock: std.Io.Mutex = .init,
    alive: bool = true,
    paused: engine_control.Pause = .{},
    status_sequence: std.atomic.Value(u32) = .init(0),
    finished: std.atomic.Value(bool) = .init(true),
    state: std.atomic.Value(u32) = .init(@backingInt(State.stopped)),
    position: @import("atomic.zig").U64 = .init(0),
    duration: @import("atomic.zig").U64 = .init(0),
    generation: @import("atomic.zig").U64 = .init(0),
    // Worker marks source replacements/seeks and decoded readiness. The
    // consumer never reads a decoder or a scene pointer from another thread.
    ios_media_revision: @import("atomic.zig").U64 = .init(0),
    ios_ready_revision: @import("atomic.zig").U64 = .init(0),
    ios_seek_intent_revision: u64 = 0, // serialized worker only
    ios_transition_lease: IosTransitionLease = .{}, // serialized worker only
    ios_seek_proven_revision: @import("atomic.zig").U64 = .init(0),
    ios_seek_generation: @import("atomic.zig").U64 = .init(0),
    ios_seek_requested_ms: @import("atomic.zig").U64 = .init(0),
    ios_seek_position_us: @import("atomic.zig").U64 = .init(0),
    // Packed with the native track generation, not a queue index or a
    // pending successor. A new lane cannot inherit the old lane's mode.
    ios_remote_access: @import("atomic.zig").U64 = .init(0),
    ios_pause_revision: @import("atomic.zig").U64 = .init(0),
    ios_pause_observed: @import("atomic.zig").U64 = .init(0),
    index: std.atomic.Value(i32) = .init(-1),
    presented_transition: @import("atomic.zig").U64 = .init(0),
    presented_overlap: clock.OverlapClock = .{},
    program_id_counter: u32 = 0,
    program_lead_id: u32 = 0,
    program_successors: program_presentation.Successors = .{},
    published_successors: @import("atomic.zig").U64 = .init(0),
    program_recovery: program_presentation.Recovery = .{},
    render_separator_markers: graph.Stereo = @splat(0),
    mix_fallback: std.atomic.Value(MixFallback) = .init(.none),
    executed_style: std.atomic.Value(automix.MixStyle) = .init(.blend),
    executed_span_ms: std.atomic.Value(u32) = .init(0),
    underruns: @import("atomic.zig").U64 = .init(0),
    rms: std.atomic.Value(u32) = .init(0),
    rms_at: std.atomic.Value(u32) = .init(0),
    rms_demand: spectrum_node.Demand = .{},
    spectrum: @import("nodes/spectrum.zig").OutputSpectrum = .{},
    spectrum_generation: u64 = 0,
    spectrum_reset: std.atomic.Value(bool) = .init(false),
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
    remote_scene_offset: i64 = 0,
    remote_follow_attached: bool = false,
    // Playback-rate fallback PCM keeps its own media position and any
    // partially queued decoder block. Only the engine worker owns these.
    legacy_scene_primary: ?CompatibilityCursor = null,
    legacy_scene_follow: ?CompatibilityCursor = null,
    legacy_lead_edge: ?CompatibilityCursor = null,
    legacy_next_edge: ?CompatibilityCursor = null,
    compatibility_next_unavailable: bool = false,
    stream_buffer: [1024]f32 = undefined,
    wide_follow_buffer: [1024]f32 = undefined,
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
    silence_update_pending: bool = false,
    pcm_filtered: bool = false,
    // Media position of the last sample read by the producer. A stretch
    // cursor may have fetched samples well ahead of the presented position.
    lead_read_frame: u64 = 0,
    equalizer_settings: std.atomic.Value(u32) = .init(0),
    ramp: dsp.Ramp = .{},
    output_volume: @import("output/volume.zig").Volume = .{},
    render_paused: bool = false,
    metadata: []u8 = &.{},
    previous_metadata: []u8 = &.{},

    pub fn create(allocator: std.mem.Allocator, headless: bool) !*Engine {
        return createWithRate(allocator, headless, 0);
    }
    pub fn createWithRate(allocator: std.mem.Allocator, headless: bool, requested_rate: u32) !*Engine {
        if (headless) return createWithBackend(allocator, null, requested_rate);
        const native = @import("output/miniaudio.zig");
        return createWithDeviceFactory(allocator, .{
            .open = native.openAutomatic,
            .automatic = native.openAutomaticAtRate,
            .configured = native.openConfigured,
        }, requested_rate);
    }

    pub fn createWithBackend(allocator: std.mem.Allocator, open_backend: ?backend.Open, headless_rate: u32) !*Engine {
        return createInternal(allocator, open_backend, null, headless_rate);
    }

    pub fn createWithDeviceFactory(allocator: std.mem.Allocator, factory: DeviceFactory, requested_rate: u32) !*Engine {
        return createInternal(allocator, factory.open, factory, requested_rate);
    }

    fn createInternal(allocator: std.mem.Allocator, open_backend: ?backend.Open, factory: ?DeviceFactory, headless_rate: u32) !*Engine {
        const self = try allocator.create(Engine);
        errdefer allocator.destroy(self);
        var work_ready = try Wake.init();
        errdefer work_ready.deinit();
        var request_done = try Wake.init();
        errdefer request_done.deinit();
        self.* = .{
            .allocator = allocator,
            .output = try Ring(Frame).init(allocator, 65536),
            .queue = queue.Queue.init(allocator),
            .work_ready = work_ready,
            .request_done = request_done,
            .device_factory = factory,
            .headless = open_backend == null,
        };
        self.rate = if (headless_rate != 0) headless_rate else DefaultRate;
        errdefer self.output.deinit(allocator);
        if (open_backend) |open_device| {
            const device = if (factory != null and headless_rate != 0)
                try factory.?.automatic(renderCallback, self, headless_rate)
            else
                try open_device(renderCallback, self);
            self.device = device;
            self.rate = device.sample_rate;
        }
        errdefer self.closeDevice();
        if (self.rate == 0) return error.InvalidOutputFormat;
        const initial_layout = try deviceLayout(self.device);
        if (initial_layout.channels() > 2) {
            self.wide = try wide_playback.Program.create(allocator, self.rate, initial_layout, self.output.data.len);
            self.wide_active.store(true, .release);
        }
        errdefer if (self.wide) |wide| wide.destroy(allocator);
        self.callback_pcm = try self.buildDeviceMapper(self.device);
        self.compatibility_pcm = try channel_bed.matrix(allocator, self.programLayout(), .stereo, &.{});
        self.callback_output = try OutputStage.create(allocator, self.callback_pcm, self.rate);
        errdefer self.callback_output.destroy();
        self.compatibility_output = try OutputStage.create(allocator, self.compatibility_pcm, self.rate);
        errdefer self.compatibility_output.destroy();
        self.headphone_output = try OutputStage.create(allocator, try output_sink.Mapper.init(.stereo, .stereo, .direct), self.rate);
        errdefer self.headphone_output.destroy();
        self.render_nodes = PlaybackNodes.init(&self.equalizer_settings);
        self.render_nodes.enablePresentation();
        self.render_nodes.separated_mixer.voice_target = &self.render_nodes.stems.gain[0];
        self.graph_history = try allocator.alloc(History, separatorLatency(self.rate) + graph.block_frames);
        @memset(self.graph_history, .{});
        errdefer allocator.free(self.graph_history);
        self.render_graph = .{ .current = try self.render_nodes.compile(allocator, self.rate, false, null) };
        errdefer self.render_graph.deinit();
        if (self.device) |*device| device.setRouteWakeup(routeWake);
        if (@import("decode/eac3_joc/tables.zig").bundled) |bytes| try self.replaceJocAsset(bytes);
        errdefer if (self.joc_asset) |asset| allocator.destroy(asset);
        self.thread = try std.Thread.spawn(.{}, worker, .{self});
        return self;
    }
    /// The host must stop publishing public API calls before destroying the
    /// Engine handle. Native render and pose callbacks are quiesced here.
    pub fn destroy(self: *Engine) void {
        if (engine_control.inCallback() or !self.api_lifetime.close()) return;
        // A call already admitted may have a request on its stack. Do not
        // release its engine or wake objects before its last access.
        while (self.api_lifetime.hasBorrowers()) c.fa_sleep_ms(1);
        var request: Request = .{ .kind = .shutdown };
        _ = self.submitRequest(&request);
        self.thread.?.join();
        self.closeDevice();
        self.closeScene();
        if (self.headphone) |filter| filter.destroy(self.allocator);
        if (self.desktop_headphone.load(.acquire)) |filter| filter.destroy(self.allocator);
        self.head_pose.deinit();
        if (self.joc_asset) |asset| self.allocator.destroy(asset);
        self.work_ready.deinit();
        self.request_done.deinit();
        self.render_graph.deinit();
        self.callback_output.destroy();
        self.compatibility_output.destroy();
        self.headphone_output.destroy();
        if (self.separator_node) |sep| sep.release();
        if (self.incoming_separator_node) |sep| sep.release();
        for (&self.wide_voices) |*slot| if (slot.load(.monotonic)) |sep| sep.release();
        self.allocator.free(self.graph_history);
        self.releaseQueue();
        self.queue.deinit();
        self.output.deinit(self.allocator);
        if (self.wide) |wide| wide.destroy(self.allocator);
        self.allocator.free(self.metadata);
        self.allocator.free(self.previous_metadata);
        const allocator = self.allocator;
        allocator.destroy(self);
    }
    pub fn enterApi(self: *const Engine) bool {
        return @constCast(self).api_lifetime.enter();
    }
    pub fn leaveApi(self: *const Engine) void {
        @constCast(self).api_lifetime.leave();
    }
    pub fn submit(self: *Engine, request: *Request) bool {
        if (engine_control.inCallback() or request.kind == .shutdown or !self.enterApi()) return false;
        defer self.leaveApi();
        return self.submitRequest(request);
    }
    fn submitRequest(self: *Engine, request: *Request) bool {
        self.api_mutex.lockUncancelable(control_io);
        defer self.api_mutex.unlock(control_io);
        if (request.kind != .shutdown and self.api_lifetime.isClosed()) return false;
        self.api_busy.store(true, .release);
        defer self.api_busy.store(false, .release);
        self.request.store(request, .release);
        self.work_ready.notify();
        while (true) {
            const ticket = self.request_done.ticket();
            if (request.done.load(.acquire)) break;
            self.request_done.wait(ticket);
        }
        return request.success;
    }
    pub fn setEqualizer(self: *Engine, settings: u32) void {
        self.equalizer_settings.store(settings, .release);
        self.work_ready.notify();
    }
    pub fn setPaused(self: *Engine, paused: bool) void {
        self.paused.store(paused, .release);
        if (ios_host_session) _ = self.ios_pause_revision.fetchAdd(1, .acq_rel);
        if (paused) self.spectrum_reset.store(true, .release);
        if (park_native_output and !self.headless) {
            if (!paused) self.device_park_at.store(0, .release);
            self.work_ready.notify();
        }
    }
    pub fn cancelScheduledResume(self: *Engine) void {
        self.paused.cancel();
        if (park_native_output and !self.headless) self.work_ready.notify();
    }
    pub fn scheduleResume(self: *Engine, deadline: u64) void {
        self.paused.schedule(deadline);
        if (park_native_output and !self.headless) self.work_ready.notify();
    }
    fn publishMedia(self: *Engine, position: ?u64, duration: ?u64, generation: ?u64) void {
        // Render is sole writer while playing; control writes before start or
        // after stopDevice, and manual render is excluded during commands.
        _ = self.status_sequence.fetchAdd(1, .seq_cst);
        if (position) |value| self.position.store(value, .seq_cst);
        if (duration) |value| self.duration.store(value, .seq_cst);
        if (generation) |value| self.generation.store(value, .seq_cst);
        _ = self.status_sequence.fetchAdd(1, .seq_cst);
    }
    pub fn status(self: *const Engine) Status {
        // This is a non-RT read. The writer never waits for a reader.
        for (0..64) |_| {
            const version = self.status_sequence.load(.seq_cst);
            if (version & 1 != 0) continue;
            const position = self.position.load(.seq_cst);
            const duration = self.duration.load(.seq_cst);
            const generation = self.generation.load(.seq_cst);
            if (self.status_sequence.load(.seq_cst) != version) continue;
            const paused = self.paused.load(.acquire);
            // Nominal transport speed, not pitch or an AutoMix lane's tempo.
            return .{ .position_ms = position, .duration_ms = duration, .paused = @intFromBool(paused), .speed = if (paused or self.state.load(.acquire) == @backingInt(State.stopped)) 0 else 1, .generation = generation };
        }
        return .{ .position_ms = 0, .duration_ms = 0, .paused = 1, .speed = 0, .generation = 0 };
    }
    pub fn iosTransportStatus(self: *Engine) ?IosTransportStatus {
        if (!ios_host_session or self.headless) return null;
        for (0..4) |_| {
            const revision = self.ios_media_revision.load(.acquire);
            const status_read = self.status();
            const transport_state = self.state.load(.acquire);
            var flags: u32 = 0;
            if (revision != 0 and self.ios_ready_revision.load(.acquire) == revision) {
                flags |= IosTransportStatus.media_ready;
                if (self.graph_clock.read()) |point| {
                    if (point.generation == status_read.generation)
                        flags |= IosTransportStatus.presentation_ready;
                }
            }
            if (self.source_failed.load(.acquire)) flags |= IosTransportStatus.source_failed;
            const source_access = self.ios_remote_access.load(.acquire);
            if ((source_access & ~@as(u64, 3)) == (status_read.generation << 2)) {
                flags |= switch (source_access & 3) {
                    @intFromEnum(StreamWorker.SourceAccess.range) => IosTransportStatus.remote_range,
                    @intFromEnum(StreamWorker.SourceAccess.sequential) => IosTransportStatus.remote_sequential,
                    @intFromEnum(StreamWorker.SourceAccess.local_reopen) => IosTransportStatus.local_reopen,
                    else => 0,
                };
            }
            // All device start/stop/replace operations publish under this
            // lock. Never block or make the worker run a synchronous query.
            if (self.device_lock.tryLock()) {
                defer self.device_lock.unlock(control_io);
                const pause_revision = self.ios_pause_revision.load(.acquire);
                if (!self.device_running and self.paused.deadline() == 0 and
                    pause_revision == self.ios_pause_observed.load(.acquire))
                {
                    if (self.device) |device| if (device.ops.ios_output_quiescent) |query| {
                        if (query(device.context) and self.ios_pause_revision.load(.acquire) == pause_revision)
                            flags |= IosTransportStatus.output_quiescent;
                    };
                }
            }
            if (self.ios_media_revision.load(.acquire) == revision)
                return .{ .playback = status_read, .media_revision = revision, .state = transport_state, .flags = flags };
        }
        return null;
    }

    pub fn iosPausedSeekPoint(self: *Engine) ?IosPausedSeekPoint {
        if (!ios_host_session or self.headless or !self.device_lock.tryLock()) return null;
        defer self.device_lock.unlock(control_io);
        const pause_revision = self.ios_pause_revision.load(.acquire);
        if (self.device_running or self.paused.deadline() != 0 or
            self.ios_pause_observed.load(.acquire) != pause_revision) return null;
        const device = self.device orelse return null;
        const quiescent = device.ops.ios_output_quiescent orelse return null;
        if (!quiescent(device.context)) return null;
        const revision = self.ios_media_revision.load(.acquire);
        if (revision == 0 or self.ios_seek_proven_revision.load(.acquire) != revision or
            self.source_failed.load(.acquire) or self.singPitch() != 1 or !self.paused.load(.acquire) or
            self.state.load(.acquire) != @backingInt(State.paused)) return null;
        const generation = self.ios_seek_generation.load(.monotonic);
        if (self.generation.load(.acquire) != generation) return null;
        // An ordinary later pause belongs to the actual advancing render
        // clock, not the pre-render evidence for this seek.
        if (self.graph_clock.read()) |point| if (point.generation == generation) return null;
        const result: IosPausedSeekPoint = .{
            .media_revision = revision,
            .generation = generation,
            .requested_ms = self.ios_seek_requested_ms.load(.monotonic),
            .decoded_position_us = self.ios_seek_position_us.load(.monotonic),
        };
        if (self.ios_media_revision.load(.acquire) != revision or
            self.ios_seek_proven_revision.load(.acquire) != revision or !self.paused.load(.acquire)) return null;
        return result;
    }

    fn invalidateIosMedia(self: *Engine) void {
        if (!ios_host_session) return;
        self.ios_seek_intent_revision = 0;
        self.ios_transition_lease = .{};
        self.ios_seek_proven_revision.store(0, .release);
        self.ios_remote_access.store(0, .release);
        self.ios_ready_revision.store(0, .release);
        _ = self.ios_media_revision.fetchAdd(1, .acq_rel);
    }

    fn updateIosMediaReady(self: *Engine) void {
        if (!ios_host_session) return;
        if (self.stream_worker) |stream| {
            const source_access = stream.source_access.load(.acquire);
            if (source_access != .unknown) {
                const access = (self.sequence << 2) | @as(u64, @intFromEnum(source_access));
                if (self.ios_remote_access.load(.monotonic) != access)
                    self.ios_remote_access.store(access, .release);
            }
        }
        const revision = self.ios_media_revision.load(.monotonic);
        if (revision == 0 or self.source_failed.load(.acquire)) return;
        const ready = self.ios_ready_revision.load(.monotonic) == revision;
        const want_seek = self.ios_seek_intent_revision == revision and !self.silence_enabled and
            self.singPitch() == 1 and !self.lead_stretch and self.paused.load(.acquire) and
            self.ios_seek_proven_revision.load(.monotonic) != revision;
        if (ready and !want_seek) return;
        // A retained request can publish its requested position immediately.
        // Require an actual post-seek PCM record, playable scene packet or
        // a rendered point. Merely opening/probing the decoder is not enough.
        const buffered = self.output.peekForProducer();
        const pcm_ready = buffered.len() != 0 and buffered.at(0).generation == self.sequence;
        const scene_ready = if (self.scene) |scene| scene.primary.queue.available() != 0 else false;
        const presented = if (self.graph_clock.read()) |point| point.generation == self.sequence else false;
        if (!ready and (pcm_ready or scene_ready or presented)) self.ios_ready_revision.store(revision, .release);
        if (!want_seek or presented or (!pcm_ready and !scene_ready)) return;
        const evidence = if (self.stream_worker) |stream|
            stream.iosSeekEvidence()
        else if (self.current) |*local|
            local.ios_seek_evidence
        else
            null;
        if (evidence) |point| {
            // Named PCM can rewrite Decoder.rate to the source rate. A
            // Scene bridge into a different engine rate is intentionally
            // outside this proof even if the decoder itself needed no SRC.
            if (point.rate != self.rate) return;
            self.ios_seek_generation.store(self.sequence, .monotonic);
            self.ios_seek_requested_ms.store(point.requested_ms, .monotonic);
            self.ios_seek_position_us.store(point.position_us, .monotonic);
            self.ios_seek_proven_revision.store(revision, .release);
        }
    }

    pub fn presentedSpectrum(self: *Engine) @import("nodes/spectrum.zig").Power {
        const now: u32 = @truncate(c.fa_monotonic_ns() / 1000000);
        self.spectrum.request(now);
        if (self.state.load(.acquire) == 0 or self.paused.load(.acquire) or
            self.reset_graph.load(.acquire) or self.spectrum_reset.load(.acquire)) return .{};
        const delay_ns = self.outputDelay();
        // Approximate one display frame of readback/render lead. A backend timestamp
        // anchors this to the device queue rather than the decoder's media position.
        const lag_ms: u32 = @intCast(@max(0, @divTrunc(delay_ns, 1000000) - 16));
        return self.spectrum.readRequestedPower(now, now -% lag_ms);
    }
    pub fn visualSpectrum(self: *Engine) @import("nodes/spectrum.zig").Power {
        const now: u32 = @truncate(c.fa_monotonic_ns() / 1000000);
        self.spectrum.visual.request(now);
        if (self.state.load(.acquire) == 0 or self.paused.load(.acquire) or
            self.reset_graph.load(.acquire) or self.spectrum_reset.load(.acquire)) return .{};
        const lag: u32 = @intCast(@max(0, @divTrunc(self.outputDelay(), 1000000) - 16));
        return self.spectrum.visual.readRequestedPower(now, now -% lag);
    }
    fn deviceLayout(device: ?backend.Device) !graph.Layout {
        const d = device orelse return .stereo;
        // Backward-compatible headless/test backends can omit the snapshot.
        // Miniaudio always supplies an exact float callback layout.
        if (d.open_formats.callback.channels == 0) return .stereo;
        if (d.open_formats.callback.sample_rate != d.sample_rate) return error.InvalidOutputFormat;
        return output_sink.layoutOf(&d.open_formats.callback);
    }

    fn programLayout(self: *const Engine) graph.Layout {
        return if (self.wide) |wide| wide.layout else .stereo;
    }

    fn programNamedLayout(self: *const Engine) ?graph.Layout {
        return if (self.wide) |wide| wide.layout else null;
    }

    fn buildDeviceMapper(self: *const Engine, device: ?backend.Device) !output_sink.Mapper {
        return channel_bed.matrix(self.allocator, self.programLayout(), try deviceLayout(device), &.{});
    }

    pub fn outputRms(self: *Engine) f32 {
        if (!park_native_output) return @bitCast(self.rms.load(.acquire));
        const now: u32 = @truncate(c.fa_monotonic_ns() / std.time.ns_per_ms);
        self.rms_demand.request(now);
        if (self.paused.load(.acquire) or self.state.load(.acquire) == @backingInt(State.stopped) or
            !spectrum_node.Demand.fresh(now, self.rms_at.load(.acquire))) return 0;
        return @bitCast(self.rms.load(.acquire));
    }

    fn measureRms(self: *Engine, now: u32) bool {
        return !park_native_output or self.rms_demand.active(now);
    }

    fn publishRms(self: *Engine, measure: bool, energy: f64, samples: usize) void {
        if (!measure) return;
        self.rms.store(@bitCast(@as(f32, @floatCast(@sqrt(energy / @as(f64, @floatFromInt(@max(samples, 1))))))), .release);
        if (park_native_output) self.rms_at.store(self.spectrum.clock_ms, .release);
    }

    fn outputDelay(self: *const Engine) i64 {
        const lock = @constCast(&self.device_lock);
        lock.lockUncancelable(control_io);
        defer lock.unlock(control_io);
        const device = self.device orelse return -1;
        return device.ops.presentation_delay_ns(device.context);
    }
    fn startDevice(self: *Engine) bool {
        if (park_native_output and !self.device_running) {
            if (self.paused.load(.acquire) or self.state.load(.acquire) == @backingInt(State.stopped))
                return true;
        }
        return self.startOutputDevice();
    }
    fn startOutputDevice(self: *Engine) bool {
        self.device_lock.lockUncancelable(control_io);
        defer self.device_lock.unlock(control_io);
        const device = self.device orelse return true;
        self.device_park_at.store(0, .release);
        self.device_pause_fallback_at = 0;
        self.device_running = device.ops.start(device.context);
        return self.device_running;
    }
    fn stopDevice(self: *Engine) void {
        self.device_lock.lockUncancelable(control_io);
        defer self.device_lock.unlock(control_io);
        if (self.device) |device| device.ops.stop(device.context);
        self.device_running = false;
        self.device_park_at.store(0, .release);
        self.device_pause_fallback_at = 0;
        self.output_delay_at.store(0, .release);
    }
    fn closeDevice(self: *Engine) void {
        self.device_lock.lockUncancelable(control_io);
        defer self.device_lock.unlock(control_io);
        if (self.device) |device| {
            device.setRouteWakeup(null);
            device.ops.close(device.context);
        }
        self.device = null;
        self.device_running = false;
    }

    fn adoptIdleProgram(self: *Engine) !void {
        if (self.current != null or self.stream_worker != null or self.device_running) return;
        const device = self.device orelse return;
        const target = try deviceLayout(device);
        const requested: graph.Layout = if (target.channels() > 2) target else .stereo;
        const current_layout = self.programLayout();
        if (requested.eql(&current_layout)) {
            self.refreshDesktopHeadphones();
            return;
        }
        const wide = if (requested == .stereo) null else try wide_playback.Program.create(self.allocator, self.rate, requested, self.output.data.len);
        errdefer if (wide) |program| program.destroy(self.allocator);
        const device_mapping = try channel_bed.matrix(self.allocator, requested, target, &.{});
        const compatibility = try channel_bed.matrix(self.allocator, requested, .stereo, &.{});
        const device_output = try OutputStage.create(self.allocator, device_mapping, self.rate);
        errdefer device_output.destroy();
        const compatibility_output = try OutputStage.create(self.allocator, compatibility, self.rate);
        errdefer compatibility_output.destroy();
        // A program-layout change rebinds only the final renderer. Do not
        // forget the user's bank (nor replace it with the desktop preset).
        var installed_state = if (self.headphone) |installed| try installed.prepareProgram(self, requested, false) else null;
        errdefer if (installed_state) |*state| state.deinit(self.allocator);
        const automatic = self.desktop_headphone.load(.acquire);
        const automatic_state = if (automatic) |filter| try filter.prepareProgram(self, requested, !ios_host_session) else null;
        self.desktop_spatial_gate.store(false, .release);
        if (installed_state) |state| self.headphone.?.swapProgram(self, state);
        if (automatic_state) |state| automatic.?.swapProgram(self, state);
        self.headphone_discontinuity.store(true, .release);
        if (self.wide) |old| old.destroy(self.allocator);
        self.wide = wide;
        self.wide_active.store(wide != null, .release);
        self.callback_pcm = device_mapping;
        self.compatibility_pcm = compatibility;
        self.callback_output.destroy();
        self.compatibility_output.destroy();
        self.callback_output = device_output;
        self.compatibility_output = compatibility_output;
        self.reset_graph.store(true, .release);
        self.refreshDesktopHeadphones();
    }

    fn routeWake(context: ?*anyopaque) callconv(.c) void {
        const self: *Engine = @ptrCast(@alignCast(context orelse return));
        self.work_ready.notify();
    }

    /// Route replacement stays on the control worker. Keep the media clock,
    /// decoder, queued PCM and both tracks' graph state on the same timeline.
    /// A backend that cannot supply the existing callback rate fails without
    /// committing the replacement; it may run at another *native* rate.
    fn replaceOutput(self: *Engine, config: ?StoredRoute) !void {
        if (ios_host_session) self.ios_headphone_epoch.store(0, .release);
        const factory = self.device_factory orelse return error.OutputRouteUnavailable;
        const proposed = if (config) |*route|
            try self.prepareOutput(factory, route.forRate(self.rate), false)
        else
            self.prepareOutput(factory, null, false) catch |err| switch (err) {
                error.UnsupportedOutputRoute, error.MissingSpeakerGeometry, error.UnsupportedBassRoute,
                error.InvalidOutputFormat, error.InvalidOutputLayout, error.IncompatibleCallbackRate,
                => try self.prepareOutput(factory, .{ .sample_rate = self.rate }, true),
                else => return err,
            };
        const next = proposed.device;
        const device_output = proposed.stage;
        const mapper = device_output.mapping;
        errdefer next.ops.close(next.context);
        errdefer device_output.destroy();

        self.device_lock.lockUncancelable(control_io);
        defer self.device_lock.unlock(control_io);
        const previous = self.device orelse return error.OutputRouteUnavailable;
        // A previous rollback may have failed to restart the old endpoint.
        // Re-negotiating during live playback must still start the replacement.
        const wants_running = (!park_native_output or !self.paused.load(.acquire)) and
            (self.device_running or
                (self.state.load(.acquire) != @backingInt(State.stopped) and (self.current != null or self.stream_ready)));
        // Stop is the render-callback handoff, not device_lock: the callback
        // never takes this lock. Even an already-stopped device can be
        // stopped again before snapshotting its last filter history.
        previous.ops.stop(previous.context);
        const old_mapper = self.callback_pcm;
        const old_output = self.callback_output;
        self.headphone_route_suspended.store(true, .release);
        const old_desktop_gate = self.desktop_spatial_gate.swap(false, .acq_rel);
        self.callback_pcm = mapper;
        self.callback_output = device_output;
        self.device = next;
        self.device_park_at.store(0, .release);
        self.device_pause_fallback_at = 0;
        self.headphone_discontinuity.store(true, .release);
        self.output_delay_at.store(0, .release);
        if (wants_running and !next.ops.start(next.context)) {
            // A failed start may have made a priming callback; synchronize
            // with it before restoring the old mapper and filter history.
            next.ops.stop(next.context);
            self.callback_pcm = old_mapper;
            self.callback_output = old_output;
            self.device = previous;
            self.desktop_spatial_gate.store(old_desktop_gate, .release);
            self.headphone_route_suspended.store(false, .release);
            self.device_running = previous.ops.start(previous.context);
            if (!self.device_running) previous.ops.stop(previous.context);
            return error.AudioDeviceUnavailable;
        }
        self.device_running = wants_running;
        // Only a committed endpoint change revokes the old route and pose
        // calibration. A rejected candidate never owned that configuration.
        _ = self.head_pose.configure(.unclassified, .fixed, null, null);
        self.headphone_route_suspended.store(false, .release);
        previous.setRouteWakeup(null);
        previous.ops.close(previous.context);
        old_output.destroy();
        self.route_seen = 0;
        self.route_retry_generation = 0;
        self.route_retry_count = 0;
        self.route_retry_at_ns = 0;
        self.route_epoch +%= 1;
        self.last_route_error.store(0, .release);
        next.setRouteWakeup(routeWake);
    }

    const PreparedOutput = struct { device: backend.Device, stage: *OutputStage };

    fn prepareOutput(self: *Engine, factory: DeviceFactory, request: ?backend.Requested, stereo_fallback: bool) !PreparedOutput {
        var next = if (request) |format|
            try factory.configured(renderCallback, self, format)
        else
            try factory.automatic(renderCallback, self, self.rate);
        errdefer next.ops.close(next.context);
        if (next.sample_rate != self.rate) return error.IncompatibleCallbackRate;
        const map = try self.buildDeviceMapper(next);
        if (stereo_fallback) {
            if (!map.destination.eql(&@as(graph.Layout, .stereo))) return error.InvalidOutputLayout;
            next.open_formats.layout_choice = .stereo_fallback;
        }
        return .{ .device = next, .stage = try OutputStage.create(self.allocator, map, self.rate) };
    }

    /// These checks use the immutable snapshot of this opened endpoint, not
    /// the current system default or the user's selected virtual speaker bus.
    fn desktopHeadphoneRoute(self: *const Engine, device: backend.Device) bool {
        const host = @import("builtin").os.tag;
        if (host != .windows and host != .macos) return false;
        const formats = &device.open_formats;
        if (device.routeChanged() or !device.desktopRouteStable() or formats.kind != .headphones) return false;
        const stereo: []const backend.Channel = &.{ .front_left, .front_right };
        if (!std.mem.eql(backend.Channel, formats.callback.orderedMap() orelse return false, stereo) or
            !std.mem.eql(backend.Channel, formats.backend_stream.orderedMap() orelse return false, stereo)) return false;
        if (formats.system_mix) |mix| {
            if (!std.mem.eql(backend.Channel, mix.orderedMap() orelse return false, stereo)) return false;
        }
        // A previous wide program may still be playing across a physical
        // route change. Do not reinterpret its frames. The next idle adoption
        // will install the correct stereo program and re-evaluate eligibility.
        return !self.wide_active.load(.acquire) and !device.routeChanged() and device.desktopRouteStable();
    }

    fn ensureDesktopHeadphoneFilter(self: *Engine) ?*HeadphoneFilter {
        if (self.desktop_headphone.load(.acquire)) |filter| return filter;
        const filter = HeadphoneFilter.create(self, .builtin, !ios_host_session) catch return null;
        // The engine worker is the only publisher. Filters survive every
        // scene and output route, including dry playback and active fades.
        self.desktop_headphone.store(filter, .release);
        return filter;
    }

    /// Immutable choice on the control worker, or while device/headless
    /// rendering owns the published filters. Selection itself never enables HRTF.
    fn selectedHeadphoneFilter(self: *const Engine) ?*HeadphoneFilter {
        return self.headphone orelse self.desktop_headphone.load(.acquire);
    }

    pub fn iosSoftwareHeadphoneTrusted(self: *const Engine) bool {
        if (!ios_host_session or self.headless) return false;
        const lease = self.ios_headphone_epoch.load(.acquire);
        return lease != 0 and lease == fa_ios_audio_route_epoch();
    }

    fn setIosHeadphoneRoute(self: *Engine, route: u32, route_epoch: u64) !void {
        if (!ios_host_session or self.headless) return error.InvalidPlatform;
        // Native route classifier grants verified stereo headphones only.
        // Mode 3 additionally requests Core Motion, never a system renderer.
        if ((route == 2 or route == 3) and self.ios_headphone_mode == route and
            self.ios_headphone_epoch.load(.acquire) == route_epoch and
            self.iosSoftwareHeadphoneTrusted()) return;
        self.ios_headphone_epoch.store(0, .release);
        self.ios_headphone_mode = 0;
        _ = self.head_pose.configure(if (route == 1) .system_spatialized else .unclassified, .fixed, null, null);
        if (route != 2 and route != 3) return;
        if (route_epoch == 0 or fa_ios_audio_route_epoch() != route_epoch or self.wide != null)
            return error.SoftwareHeadphoneRouteUnavailable;
        const device = self.device orelse return error.SoftwareHeadphoneRouteUnavailable;
        const stereo: []const backend.Channel = &.{ .front_left, .front_right };
        if (device.routeChanged() or !std.mem.eql(backend.Channel, device.open_formats.callback.orderedMap() orelse
            return error.SoftwareHeadphoneRouteUnavailable, stereo) or
            !std.mem.eql(backend.Channel, device.open_formats.backend_stream.orderedMap() orelse
            return error.SoftwareHeadphoneRouteUnavailable, stereo)) return error.SoftwareHeadphoneRouteUnavailable;
        // The same compact measured bank is immutable until Engine teardown.
        // Using the fixed-pose fallback slot never grants route permission.
        // An already active scene may need its next track to use this bank.
        if (self.selectedHeadphoneFilter() == null and self.ensureDesktopHeadphoneFilter() == null)
            return error.SoftwareHeadphoneRouteUnavailable;
        if (device.routeChanged() or fa_ios_audio_route_epoch() != route_epoch)
            return error.SoftwareHeadphoneRouteUnavailable;
        if (!self.head_pose.configure(.software_headphones, .fixed, null, null))
            return error.SoftwareHeadphoneRouteUnavailable;
        if (route == 3) {
            if (comptime ios_host_session and @import("build_options").apple_head_motion) {
                const Native = struct {
                    extern "c" fn fa_apple_pose_available() bool;
                    extern "c" fn fa_apple_pose_start(*anyopaque, @import("spatial/pose_session.zig").NativeSample) ?*anyopaque;
                    extern "c" fn fa_apple_pose_stop(*anyopaque) void;
                    const backend = @import("spatial/pose_session.zig").NativeBackend{
                        .available = fa_apple_pose_available,
                        .start = fa_apple_pose_start,
                        .stop = fa_apple_pose_stop,
                    };
                };
                // Apple headphone axes: X right, Y forward, Z up; SOFA
                // forward/left/up -> native Y/-X/Z via +90 degrees about Z.
                // The iOS bridge verifies attitude direction against motion
                // samples before emitting active head-to-world quaternions.
                _ = self.head_pose.configure(.software_headphones, .apple_headphones, .{
                    .sofa_to_native_w = 0.7071067811865476,
                    .sofa_to_native_x = 0,
                    .sofa_to_native_y = 0,
                    .sofa_to_native_z = 0.7071067811865476,
                    .attitude_is_world_to_head = 0,
                }, &Native.backend);
            }
        }
        if (device.routeChanged() or fa_ios_audio_route_epoch() != route_epoch) {
            _ = self.head_pose.configure(.unclassified, .fixed, null, null);
            return error.SoftwareHeadphoneRouteUnavailable;
        }
        self.headphone_discontinuity.store(true, .release);
        self.ios_headphone_mode = route;
        self.ios_headphone_epoch.store(route_epoch, .release);
    }

    pub fn iosHeadphoneRouteState(self: *Engine) u32 {
        if (!ios_host_session or !self.device_lock.tryLock()) return 0;
        defer self.device_lock.unlock(control_io);
        if (!self.softwareHeadphoneRouteActive()) return 0;
        const route = self.render_route.load(.acquire);
        return if (!self.headphone_discontinuity.load(.acquire) and !self.paused.load(.acquire) and
            self.state.load(.acquire) == @backingInt(State.playing) and
            (route == .pcm_headphones or route == .scene_headphones)) 3 else 1;
    }

    fn softwareHeadphoneRouteActive(self: *const Engine) bool {
        if (ios_host_session and !self.iosSoftwareHeadphoneTrusted()) return false;
        if (self.headphone_route_suspended.load(.acquire)) return false;
        const authorization = self.head_pose.currentRoute();
        if (authorization == .system_spatialized) return false;
        const device = self.device orelse return authorization == .software_headphones;
        if (device.routeChanged()) return false;
        if (authorization == .software_headphones) {
            // Explicit host authorization is independent of the desktop
            // preference, but never outlives native reroute uncertainty.
            if (comptime @import("builtin").os.tag == .windows or @import("builtin").os.tag == .macos) {
                if (device.ops.desktop_route_stable != null and !device.desktopRouteStable()) return false;
            }
            return true;
        }
        return self.desktop_spatial_gate.load(.acquire) and device.desktopRouteStable();
    }

    fn refreshDesktopHeadphones(self: *Engine) void {
        const route = self.device orelse {
            self.desktop_spatial_gate.store(false, .release);
            return;
        };
        if (!self.desktop_spatial_requested or !self.desktopHeadphoneRoute(route)) {
            self.desktop_spatial_gate.store(false, .release);
            return;
        }
        if (self.selectedHeadphoneFilter() == null and self.ensureDesktopHeadphoneFilter() == null) {
            self.desktop_spatial_gate.store(false, .release);
            return;
        }
        self.desktop_spatial_gate.store(!route.routeChanged() and route.desktopRouteStable(), .release);
    }

    pub fn requestDesktopHeadphones(self: *Engine, enabled: bool) bool {
        var r: Request = .{ .kind = .desktop_headphones, .a = @intFromBool(enabled) };
        return self.submit(&r);
    }

    pub fn desktopHeadphoneStatus(self: *Engine) u32 {
        self.device_lock.lockUncancelable(control_io);
        defer self.device_lock.unlock(control_io);
        const device = self.device orelse return 0;
        if (!self.desktopHeadphoneRoute(device)) return 1;
        if (!self.desktop_spatial_gate.load(.acquire) or !self.softwareHeadphoneRouteActive()) return 2;
        const render_route = self.render_route.load(.acquire);
        return if (self.state.load(.acquire) == @backingInt(State.playing) and
            (render_route == .pcm_headphones or render_route == .scene_headphones)) 4 else 3;
    }

    fn serviceOutputRoute(self: *Engine) void {
        if (self.device_factory == null) return;
        // The iOS host owns activation. While parked, only its explicit
        // route reprobe may open a replacement device; otherwise wait for resume.
        if (ios_host_session and self.paused.load(.acquire)) return;
        const device = self.device orelse return;
        const generation = device.routeGeneration();
        if (generation == self.route_seen) return;
        if (self.route_retry_generation != generation) {
            self.route_retry_generation = generation;
            self.route_retry_count = 0;
            self.route_retry_at_ns = 0;
        }
        if (self.route_retry_at_ns > c.fa_monotonic_ns()) return;
        self.replaceOutput(self.preferred_route) catch |err| {
            self.last_route_error.store(@intFromError(err), .release);
            const delays = [_]u64{ 100, 300, 1000 };
            if (err == error.AudioDeviceUnavailable and self.route_retry_count < delays.len) {
                self.route_retry_at_ns = c.fa_monotonic_ns() +| delays[self.route_retry_count] * std.time.ns_per_ms;
                self.route_retry_count += 1;
                return;
            }
            self.route_retry_at_ns = 0;
            self.device_lock.lockUncancelable(control_io);
            self.route_seen = generation;
            self.device_lock.unlock(control_io);
            return;
        };
        self.refreshDesktopHeadphones();
    }

    fn hasOutputContinuation(self: *const Engine) bool {
        // A Scene can temporarily run dry before a prepared successor is
        // admitted. Do not treat that interval as a terminal drain.
        return self.follow_stream != null or self.follow != null or
            (if (self.scene) |scene| scene.prepared != null or self.scene_drained.load(.acquire) else false);
    }

    fn outputPrerollAt(self: *const Engine) u64 {
        const deadline = self.paused.deadline();
        return if (deadline != 0) @max(1, deadline -| device_resume_lead_ns) else 0;
    }

    fn outputParkDeadline(self: *const Engine) u64 {
        if (self.state.load(.acquire) == @backingInt(State.stopped)) {
            return if (self.hasOutputContinuation()) 0 else self.device_park_at.load(.acquire);
        }
        if (!self.paused.load(.acquire)) return 0;
        const acknowledged = self.device_park_at.load(.acquire);
        return if (acknowledged != 0) acknowledged else self.device_pause_fallback_at;
    }

    fn serviceOutputTransport(self: *Engine) void {
        if (!park_native_output or self.device == null) return;
        const observed_pause = if (ios_host_session) self.ios_pause_revision.load(.acquire) else 0;
        // A fast resume/pause can leave an older start intent in this worker.
        // Do not let a host deactivate until the latest intent was serviced.
        defer if (ios_host_session) self.ios_pause_observed.store(observed_pause, .release);
        const now = c.fa_monotonic_ns();
        const paused = self.paused.load(.acquire);
        const preroll = self.outputPrerollAt();
        const warming = preroll != 0 and preroll <= now;
        self.device_preroll_seen = if (warming) preroll else 0;
        const stopped = self.state.load(.acquire) == @backingInt(State.stopped);
        if (paused and !warming) {
            self.device_resume_at = 0;
            self.device_resume_failures = 0;
            if (self.device_running and self.device_pause_fallback_at == 0)
                self.device_pause_fallback_at = now +| 1200 * std.time.ns_per_ms;
        } else {
            self.device_pause_fallback_at = 0;
        }
        if (self.device_running) {
            self.device_resume_at = 0;
            self.device_resume_failures = 0;
            if (!warming) {
                const park_at = self.outputParkDeadline();
                if (park_at != 0 and now >= park_at) {
                    self.stopDevice();
                    // A device that failed to callback cannot fade out. A
                    // later resume still fades in and uses the same decoder.
                    if (!stopped and self.paused.load(.acquire)) {
                        self.render_paused = true;
                        self.ramp = .{ .value = 0, .target = 0 };
                        self.presented_overlap.invalidate();
                        self.state.store(@backingInt(State.paused), .release);
                    }
                }
            }
            return;
        }
        if ((!warming and paused) or
            (stopped and (self.source_failed.load(.acquire) or !self.hasOutputContinuation())) or
            (self.current == null and !self.stream_ready) or now < self.device_resume_at) return;
        if (self.startOutputDevice()) {
            self.device_resume_at = 0;
            self.device_resume_failures = 0;
            return;
        }
        const retry_delays = [_]u64{ 100, 300, 1000 };
        if (self.device_resume_failures < retry_delays.len) {
            self.device_resume_at = now +| retry_delays[self.device_resume_failures] * std.time.ns_per_ms;
            self.device_resume_failures += 1;
            return;
        }
        self.device_resume_at = 0;
        self.device_resume_failures = 0;
        self.cancelScheduledResume();
        self.source_failed.store(true, .release);
        self.last_error.store(@intFromError(error.AudioDeviceUnavailable), .release);
        self.state.store(@backingInt(State.stopped), .release);
    }

    fn waitForWork(self: *Engine, ticket: u32) void {
        var next = if (self.route_retry_at_ns != 0) self.route_retry_at_ns else std.math.maxInt(u64);
        const now = c.fa_monotonic_ns();
        if (park_native_output and self.device != null) {
            const preroll = self.outputPrerollAt();
            // Do not lose the edge if preroll became due between servicing
            // transport and arriving here. Once serviced, an unready source
            // waits for its decoder instead of spinning on a past deadline.
            if (preroll != 0 and preroll != self.device_preroll_seen)
                next = @min(next, preroll);
            if (self.device_running and (preroll == 0 or preroll > now)) {
                const park_at = self.outputParkDeadline();
                if (park_at != 0) next = @min(next, park_at);
            }
            if (self.device_resume_at != 0) next = @min(next, self.device_resume_at);
        }
        if (next == std.math.maxInt(u64)) {
            self.work_ready.wait(ticket);
        } else if (next > now) {
            self.work_ready.waitFor(ticket, next - now);
        }
    }

    pub fn unspatializedAndroidRoute(self: *Engine) i32 {
        return @max(self.androidDryStreamStatus(), 0);
    }

    fn androidDryStreamStatus(self: *Engine) i32 {
        self.device_lock.lockUncancelable(control_io);
        defer self.device_lock.unlock(control_io);
        return queryAndroidDryStream(self.device);
    }

    fn queryAndroidDryStream(maybe_device: ?backend.Device) i32 {
        const device = maybe_device orelse return 0;
        if (device.routeChanged()) return 0;
        const query = device.ops.unspatialized_android_route orelse return 0;
        return query(device.context);
    }

    /// Host has verified that expected_id is the active media headset.
    /// Validate inside the same lock used by route replacement before
    /// publishing the gate, so a replacement cannot inherit stale approval.
    pub fn authorizeAndroidHeadphones(self: *Engine, expected_id: i32, external: bool) bool {
        if (expected_id <= 0) return false;
        self.device_lock.lockUncancelable(control_io);
        defer self.device_lock.unlock(control_io);
        const device = self.device orelse return false;
        const map = device.open_formats.callback.orderedMap() orelse return false;
        if (!std.mem.eql(backend.Channel, map, &.{ .front_left, .front_right })) return false;
        if (queryAndroidDryStream(device) != expected_id or device.routeChanged()) return false;
        return self.head_pose.configure(.software_headphones, if (external) .external else .fixed, null, null);
    }

    pub fn requestOutputRoute(self: *Engine, requested: ?backend.Requested) bool {
        var request: Request = .{ .kind = .output_route, .output_route = requested };
        return self.submit(&request);
    }

    pub fn outputFormatsSnapshot(self: *Engine, formats_out: *backend.Formats, delay_ns: *i64, route_generation: *u32) bool {
        self.device_lock.lockUncancelable(control_io);
        defer self.device_lock.unlock(control_io);
        const device = self.device orelse return false;
        const generation = device.routeGeneration();
        if (generation != 0) return false;
        const delay = device.ops.presentation_delay_ns(device.context);
        if (device.routeGeneration() != generation) return false;
        formats_out.* = device.open_formats;
        delay_ns.* = delay;
        route_generation.* = self.route_epoch;
        return true;
    }

    pub fn setRoomTailStrength(self: *Engine, strength: f32) void {
        self.room_strength.set(strength);
    }

    fn replaceHeadphone(self: *Engine, source: ?HeadphoneFilter.Source, prewarm_android: bool) !void {
        // Active scene graphs borrow the installed bank until the track retires.
        if (self.scene != null or self.lead_edge != null or self.next_edge != null) return error.SceneRendererInUse;
        const authorized = self.softwareHeadphoneRouteActive();
        // Prewarm before starting Android playback so software dry/wet can
        // change without rebuilding or stopping a running output stream.
        // This admits the asset, not the route. The host still authorizes
        // a verified headphone separately before the callback may use it.
        if (prewarm_android and (self.device_running or self.androidDryStreamStatus() == 0))
            return error.SoftwareHeadphoneRouteUnavailable;
        const stereo: graph.Layout = .stereo;
        if (source != null and ((!authorized and !prewarm_android) or !self.callback_pcm.destination.eql(&stereo)))
            return error.SoftwareHeadphoneRouteUnavailable;
        // One readiness call must never override any already installed
        // user-selected bank (including an explicitly selected built-in).
        if (prewarm_android and self.headphone != null) return;
        const next = if (source) |bank| try HeadphoneFilter.create(self, bank, false) else null;
        errdefer if (next) |filter| filter.destroy(self.allocator);
        if (next) |filter| filter.android_prewarmed = prewarm_android;
        // If clearing the explicit bank, warm any enabled desktop fallback
        // before resuming the device. The retiring pointer still wins until
        // the commit, and a failed fallback remains a dry route.
        if (next == null and self.desktop_spatial_requested) {
            if (self.device) |device| {
                if (self.desktopHeadphoneRoute(device)) _ = self.ensureDesktopHeadphoneFilter();
            }
        }
        // handle() is entered with the headless render lock already held.
        // Physical callbacks are instead quiesced by stopping the device.
        self.device_lock.lockUncancelable(control_io);
        defer self.device_lock.unlock(control_io);
        const device = self.device;
        const previous = self.headphone;
        if (self.device_running) device.?.ops.stop(device.?.context);
        self.headphone = next;
        self.headphone_discontinuity.store(true, .release);
        self.output_delay_at.store(0, .release);
        if (self.device_running and !device.?.ops.start(device.?.context)) {
            device.?.ops.stop(device.?.context);
            self.headphone = previous;
            self.device_running = device.?.ops.start(device.?.context);
            return error.AudioDeviceUnavailable;
        }
        if (previous) |filter| filter.destroy(self.allocator);
        self.refreshDesktopHeadphones();
    }

    /// Install an offline-converted, bounded HRIR bank. The host must have
    /// selected a verified software-headphone route (no OS spatializer).
    pub fn setHeadphoneHrir(self: *Engine, bytes: ?[]const u8) bool {
        var request: Request = .{
            .kind = .headphone_hrir,
            .headphone_hrir = if (bytes) |bank| .{ .measured = bank } else null,
        };
        return self.submit(&request);
    }

    /// Select the compact measured HRTF, or analytic at unsupported rates.
    /// Uses the same route and lifetime checks as a caller-supplied bank.
    pub fn useBuiltinHeadphoneHrir(self: *Engine) bool {
        var request: Request = .{ .kind = .headphone_hrir, .headphone_hrir = .builtin };
        return self.submit(&request);
    }

    pub fn prewarmAndroidHeadphoneHrir(self: *Engine) bool {
        var request: Request = .{ .kind = .headphone_hrir, .headphone_hrir = .builtin, .prewarm_android_hrir = true };
        return self.submit(&request);
    }

    /// Install or override coefficients, owned by the Engine and immutable while any
    /// decoder can borrow them. Null disables future JOC admission.
    pub fn prepareJocAsset(self: *Engine, bytes: ?[]const u8) bool {
        var request: Request = .{ .kind = .joc_asset, .joc_asset = bytes };
        return self.submit(&request);
    }

    fn replaceJocAsset(self: *Engine, bytes: ?[]const u8) !void {
        if (self.current != null or self.follow != null or self.stream_worker != null or self.follow_stream != null)
            return error.DecoderActive;
        const asset = if (bytes) |data| owned: {
            const prepared = try self.allocator.create(JocAsset);
            errdefer self.allocator.destroy(prepared);
            try prepared.load(data);
            break :owned prepared;
        } else null;
        if (self.joc_asset) |previous| self.allocator.destroy(previous);
        self.joc_asset = asset;
    }

    fn updateOutputDelay(self: *Engine) void {
        if (self.device == null or !self.device_running) return;
        const now = c.fa_monotonic_ns();
        const previous = self.output_delay_at.load(.monotonic);
        if (previous != 0 and now -| previous < 10 * std.time.ns_per_ms) return;
        const queried = self.outputDelay();
        if (queried < 0) {
            self.output_delay_at.store(0, .release);
        } else {
            self.output_delay_value.store(@intCast(queried), .release);
            self.output_delay_at.store(c.fa_monotonic_ns(), .release);
        }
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
        if (self.lead_edge) |edge| edge.destroy();
        self.lead_edge = null;
        self.legacy_lead_edge = null;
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
    fn resetOutput(self: *Engine) void {
        self.rendered_edge = null;
        self.callback_output.reset();
        self.compatibility_output.reset();
        self.headphone_output.reset();
        self.headphone_discontinuity.store(true, .release);
        self.output.reset();
        self.program_successors = .{};
        self.published_successors.store(0, .release);
        self.program_recovery = .{};
        self.keep_paired_program = false;
        self.wide_voice_source_eligible.store(false, .release);
        self.wide_pitch_source_eligible.store(false, .release);
        // Leave a gap on seek/rebase even if there were no discarded frames.
        self.wide_voice_next_frame += 1;
        if (self.wide) |wide| wide.pcm.reset();
    }

    fn stop(self: *Engine) void {
        self.cancelScheduledResume();
        self.stopDevice();
        self.device_resume_at = 0;
        self.device_resume_failures = 0;
        self.closeDecoders();
        self.closeScene();
        self.graph_clock.invalidate();
        self.invalidateIosMedia();
        self.presented_overlap.invalidate();
        self.source_failed.store(false, .release);
        if (park_native_output) self.rms.store(0, .release);
        self.resetOutput();
        self.presented_transition.store(0, .release);
        self.current_authored_stem.store(false, .release);
        self.reset_graph.store(true, .release);
        self.finished.store(true, .release);
        self.state.store(@backingInt(State.stopped), .release);
        self.publishMedia(0, 0, null);
    }
    fn open(self: *Engine, entry: queue.Entry) !decoder.Decoder {
        const rate = self.rate;
        if (self.wide) |wide| return switch (entry.item) {
            .path => |path| decoder.Decoder.openPathLayout(self.allocator, path, rate, wide.layout),
            .fd => |fd| decoder.Decoder.openFdLayout(self.allocator, fd, rate, wide.layout),
        };
        return switch (entry.item) {
            .path => |path| decoder.Decoder.openPath(self.allocator, path, rate, 2),
            .fd => |fd| decoder.Decoder.openFd(self.allocator, fd, rate, 2),
        };
    }
    fn setCrossfade(self: *Engine, milliseconds: u32) void {
        if (self.crossfade_ms == milliseconds) return;
        self.crossfade_ms = milliseconds;
        if (self.scene) |scene| {
            if (scene.prepared != null or self.follow_stream != null) self.withdrawSceneFollow(scene);
        } else if (milliseconds == 0) self.discardFollow();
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
        return self.startSelection(index, paused, false);
    }
    fn startSelection(self: *Engine, index: usize, paused: bool, previous_item: bool) !void {
        if (index >= self.queue.entries.items.len) return error.InvalidIndex;
        try self.adoptIdleProgram();
        // Open before disturbing an existing track; a broken queue item must
        // not destroy the current playback session.
        var next = try self.open(self.queue.entries.items[index]);
        const metadata = @import("metadata.zig").wire(self.allocator, &next) catch |err| {
            next.deinit();
            return err;
        };
        try self.install(next, metadata, paused, 0, @intCast(index));
        if (previous_item) self.queue.commitPrevious(index, self.mode) else self.queue.commit(index, self.mode);
        self.index.store(@intCast(index), .release);
        self.refreshGain();
    }
    fn install(self: *Engine, next: decoder.Decoder, metadata: []u8, paused: bool, position_ms: u64, index: i32) !void {
        self.stop();
        self.allocator.free(self.previous_metadata);
        self.previous_metadata = &.{};
        self.allocator.free(self.metadata);
        self.metadata = metadata;
        self.current_gain = 1;
        self.current = next;
        self.decoded_frames = position_ms * self.rate / 1000;
        self.sequence +%= 1;
        self.program_lead_id = self.nextProgramIdentity();
        self.openScene(&self.current.?, index);
        self.index.store(-1, .release);
        self.publishMedia(position_ms, next.duration_ms, self.sequence);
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
    fn openRequestSource(self: *Engine, r: *const Request, seek_ms: u64, capacity: usize, permit: ?SourcePermit) !*StreamWorker {
        const source = r.source orelse return error.InvalidAudioSource;
        if (!source.valid()) return error.InvalidAudioSource;
        const layout = self.programNamedLayout();
        return if (permit) |held|
            StreamWorker.openSpatialRetained(held, source, r.a != 0, self.rate, seek_ms, layout, capacity, &self.work_ready, self.joc_asset, r.ios_local_source)
        else
            StreamWorker.openSpatial(self.allocator, source, r.a != 0, self.rate, seek_ms, layout, capacity, &self.work_ready, self.joc_asset);
    }

    fn takeStreamMetadata(self: *Engine, stream: *StreamWorker) []u8 {
        return stream.takeMetadata(self.allocator) catch |err| {
            self.last_error.store(@intFromError(err), .release);
            return &.{};
        };
    }

    fn iosSuccessorMatched(self: *const Engine, id: u64) bool {
        if (self.follow_transition == id) return true;
        if (self.scene) |scene| if (scene.prepared) |slot| {
            if (slot.transition_id == id) return true;
        };
        for (self.queue.entries.items) |entry| if (entry.transition_id == id) return true;
        return false;
    }

    fn markIosSuccessorCommitted(self: *Engine, id: u64) void {
        if (!ios_host_session or id == 0) return;
        const lease = &self.ios_transition_lease;
        if (lease.id == id and lease.media_revision == self.ios_media_revision.load(.monotonic)) {
            if (self.scene) |scene| {
                // Promotion already moved the only Scene slot. A late
                // withdrawal could otherwise leave a mailbox flag for
                // nobody to acknowledge while the worker is parked.
                scene.withdraw.store(false, .release);
            }
            lease.phase = .committed;
        }
    }

    fn observeIosSuccessor(self: *Engine) IosTransitionState {
        const lease = &self.ios_transition_lease;
        if (lease.id == 0 or lease.media_revision != self.ios_media_revision.load(.monotonic)) return .unknown;
        if (lease.phase == .committed or lease.phase == .withdrawn) return lease.phase;
        // A Scene callback can win between the withdrawal request and its
        // next mailbox boundary. Resolve a real promotion/rejection before
        // asking whether a slot is actually gone.
        if (self.scene) |scene| {
            self.adoptScenePromotion(scene);
            self.collectRejectedScene(scene);
            if (lease.phase == .committed) return .committed;
            if (lease.phase == .withdrawing and !self.device_running and self.iosSuccessorMatched(lease.id)) {
                // start/stop/replace share the worker. A stopped output
                // has no callback lease and can't deliver a mailbox ack.
                // discardPreparedScene rechecks a completed promotion.
                self.discardPreparedScene();
                if (lease.phase == .committed) return .committed;
                self.clearQueue();
            }
        }
        if (!self.iosSuccessorMatched(lease.id)) lease.phase = .withdrawn;
        return lease.phase;
    }

    fn iosTransitionControl(self: *Engine, revision: u64, id: u64, withdraw: bool) IosTransitionState {
        if (!ios_host_session or self.headless or id == 0 or revision == 0 or
            self.ios_transition_lease.id != id or self.ios_transition_lease.media_revision != revision)
            return .unknown;
        const phase = self.observeIosSuccessor();
        if (!withdraw or phase != .prepared) return phase;
        self.ios_transition_lease.phase = .withdrawing;
        if (self.scene) |scene| {
            if (self.device_running and scene.prepared != null and scene.prepared.?.published) {
                scene.withdraw.store(true, .release);
                // No synchronous halt/restart of the outgoing audio. A
                // later native observation proves rejection or commitment.
                return .withdrawing;
            }
            self.discardPreparedScene();
        } else self.discardFollow();
        if (self.ios_transition_lease.phase == .committed) return .committed;
        self.clearQueue();
        return self.observeIosSuccessor();
    }

    fn handle(self: *Engine, r: *Request) !void {
        switch (r.kind) {
            .play_source => {
                if (r.start_ms > 1_000_000_000_000 or r.duration_ms > 1_000_000_000_000 or r.seek_ms > 1_000_000_000_000) return error.InvalidTimeline;
                // Saturation must not stop a working source. The caller
                // still owns the proposed context if no permit is available.
                const permit = if (r.retained_source) try SourcePermit.acquire() else null;
                errdefer if (permit) |held| held.release();
                self.stop();
                self.clearQueue();
                try self.adoptIdleProgram();
                const rate = self.rate;
                self.stream_worker = try self.openRequestSource(r, r.seek_ms, 32768, permit);
                if (ios_host_session) fa_ios_log_worker_stage(0, "none");
                self.remote_scene_offset = @as(i64, @intCast(r.start_ms * rate / 1000)) - @as(i64, @intCast(r.seek_ms * rate / 1000));
                self.allocator.free(self.metadata);
                self.metadata = &.{};
                self.stream_gain = 1;
                self.stream_ready = false;
                self.stream_duration = r.duration_ms;
                self.sequence +%= 1;
                self.program_lead_id = self.nextProgramIdentity();
                self.publishMedia(r.start_ms, r.duration_ms, self.sequence);
                // Only an explicit same-timeline native seek. A server-side
                // offset/transcode has a different decoder time origin.
                if (ios_host_session and r.b != 0 and r.seek_ms != 0 and r.start_ms == r.seek_ms)
                    self.ios_seek_intent_revision = self.ios_media_revision.load(.monotonic);
                self.index.store(-1, .release);
                self.paused.store(r.b != 0, .release);
                self.render_paused = r.b != 0;
                self.ramp = .{ .value = if (r.b != 0) 0 else 1, .target = if (r.b != 0) 0 else 1 };
                self.finished.store(false, .release);
                self.state.store(@backingInt(if (r.b != 0) State.paused else State.buffering), .release);
            },
            .play_path, .play_fd => {
                var replacement = queue.Queue.init(self.allocator);
                var owns_replacement = true;
                errdefer if (owns_replacement) replacement.deinit();
                if (r.kind == .play_path) try replacement.addPath(r.path) else {
                    const requested_fd = std.math.cast(c_int, r.a) orelse return error.InvalidFileDescriptor;
                    if (requested_fd < 0) return error.InvalidFileDescriptor;
                    const fd = try decoder.duplicate(requested_fd);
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
                const requested_fd = std.math.cast(c_int, r.a) orelse return error.InvalidFileDescriptor;
                if (requested_fd < 0) return error.InvalidFileDescriptor;
                const fd = try decoder.duplicate(requested_fd);
                errdefer decoder.close(fd);
                try self.queue.add(.{ .fd = fd });
            },
            .prepare_source => {
                // iOS's typed retained successor lane can also stage a
                // zero-overlap transition. Normal Android/Desktop behavior
                // and untyped/borrowed preparation are unchanged.
                const typed_ios = ios_host_session and r.retained_source and r.transition_id != 0;
                const gapless = typed_ios and r.mix_hints == null;
                if ((self.crossfade_ms == 0 and !gapless) or self.finished.load(.acquire)) return error.NoActiveCrossfade;
                if (typed_ios) {
                    const previous = self.observeIosSuccessor();
                    if (previous == .prepared or previous == .withdrawing or
                        self.ios_transition_lease.id == r.transition_id) return error.TransitionLeaseActive;
                }
                const permit = if (r.retained_source) try SourcePermit.acquire() else null;
                errdefer if (permit) |held| held.release();
                const following = try self.openRequestSource(r, 0, 1 << 20, permit);
                if (self.scene) |scene| {
                    if (scene.prepared != null) self.replacePreparedScene();
                }
                self.discardFollow();
                self.remote_follow_attached = false;
                if (r.transition_id != 0) {
                    self.clearQueue();
                    self.mix_hints = r.mix_hints;
                }
                self.follow_stream = following;
                self.beginProgramSuccessor();
                self.follow_stream_duration = r.duration_ms;
                self.follow_transition = r.transition_id;
                self.follow_frames = 0;
                self.follow_cursor.reset(0);
                if (typed_ios) self.ios_transition_lease = .{
                    .media_revision = self.ios_media_revision.load(.monotonic),
                    .id = r.transition_id,
                    .phase = .prepared,
                };
            },
            .prepare_path => {
                if (self.crossfade_ms == 0 or self.finished.load(.acquire)) return error.NoActiveCrossfade;
                if (self.scene) |scene| {
                    if (scene.prepared != null) self.replacePreparedScene();
                }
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
                if (self.scene) |scene| self.adoptScenePromotion(scene);
                if (self.active_transition == r.transition_id) return;
                if (self.follow_transition == r.transition_id or for (self.queue.entries.items) |entry| {
                    if (entry.transition_id == r.transition_id) break true;
                } else false) {
                    if (self.scene) |scene| self.withdrawSceneFollow(scene) else self.discardFollow();
                    self.clearQueue();
                }
                r.b = 1;
            },
            .ios_transition_control => {
                r.b = @backingInt(self.iosTransitionControl(r.media_revision, r.transition_id, r.a != 0));
            },
            .clear => {
                self.stopDevice();
                self.discardPreparedScene();
                defer {
                    if (self.stream_worker == null or self.stream_ready) {
                        _ = self.startDevice();
                    }
                }
                self.discardFollow();
                self.clearQueue();
                self.stream_index = -1;
                self.index.store(-1, .release);
                if (self.scene) |scene| scene.primary.queue_index = -1;
                const read = self.output.read.load(.acquire);
                for (0..self.output.available()) |i| self.output.data[(read +% i) & (self.output.data.len - 1)].index = -1;
            },
            .select => {
                const selected = std.math.cast(usize, r.a) orelse return error.InvalidIndex;
                try self.start(selected);
            },
            .move => {
                const from = std.math.cast(i32, r.a) orelse return error.InvalidIndex;
                const to = std.math.cast(i32, r.b) orelse return error.InvalidIndex;
                if (from < 0 or to < 0 or !self.queue.move(@intCast(from), @intCast(to))) return error.InvalidIndex;
                self.stopDevice();
                defer {
                    _ = self.startDevice();
                }
                self.discardPreparedScene();
                self.discardFollow();
                const read = self.output.read.load(.acquire);
                for (0..self.output.available()) |i| {
                    const frame = &self.output.data[(read +% i) & (self.output.data.len - 1)];
                    frame.index = movedIndex(frame.index, from, to);
                }
                const index = movedIndex(self.index.load(.acquire), from, to);
                self.index.store(index, .release);
                if (self.scene) |scene| scene.primary.queue_index = index;
            },
            .next, .previous => {
                const previous_item = r.kind == .previous;
                const candidate = if (previous_item) self.queue.peekPrevious(self.mode) else try self.queue.peek(self.mode);
                // Only advance shuffle history after opening and installing the
                // requested decoder. Failed navigation leaves the order intact.
                try self.startSelection(candidate orelse return error.EndOfQueue, false, previous_item);
            },
            .seek => {
                if (r.a < 0 or r.a > 1_000_000_000_000) return error.InvalidSeek;
                if (self.current == null) return error.InvalidSeek;
                self.stopDevice();
                var restore_on_error = true;
                errdefer if (restore_on_error and !self.startDevice()) {
                    self.state.store(@backingInt(State.stopped), .release);
                };
                // In case the last callback already crossed into the
                // prepared slot, resolve the audible source before seeking.
                if (self.scene) |session| self.adoptScenePromotion(session);
                if (self.current == null) return error.InvalidSeek;
                const ms: u64 = if (self.current.?.duration_ms > 0) @min(@as(u64, @intCast(r.a)), self.current.?.duration_ms) else @intCast(r.a);
                try self.current.?.seek(ms);
                if (self.lead_edge) |edge| {
                    const slot = edge.primary;
                    slot.lane.release();
                    try slot.queue.reset();
                    slot.lane.setGeneration(self.sequence);
                    slot.lane.producer_finished.store(false, .release);
                    edge.edge_frame = ms * self.rate / 1000;
                    if (self.legacy_lead_edge != null)
                        self.legacy_lead_edge = .{ .next_frame = edge.edge_frame };
                }
                self.resume_pcm = &.{};
                self.graph_clock.invalidate();
                self.invalidateIosMedia();
                self.presented_overlap.invalidate();
                if (self.scene != null) {
                    // Decoders must stop borrowing scene slots before the
                    // slots can be retired, even with the callback quiesced.
                    self.discardPreparedScene();
                    self.closeScene();
                    self.decoded_frames = ms * self.rate / 1000;
                    self.openScene(&self.current.?, self.index.load(.acquire));
                }
                self.resetOutput();
                self.reset_graph.store(true, .release);
                self.pcm = &.{};
                self.pcm_offset = 0;
                self.discardFollow();
                self.resetLeadStretch();
                self.decoded_frames = ms * self.rate / 1000;
                self.publishMedia(ms, null, null);
                if (ios_host_session and self.paused.load(.acquire))
                    self.ios_seek_intent_revision = self.ios_media_revision.load(.monotonic);
                self.refreshGain();
                self.spectrum_reset.store(true, .release);
                try self.resetSilence();
                self.finished.store(false, .release);
                if (park_native_output) {
                    const paused = self.paused.load(.acquire);
                    if (paused) {
                        self.render_paused = true;
                        self.ramp = .{ .value = 0, .target = 0 };
                    }
                    self.state.store(@backingInt(if (paused) State.paused else State.buffering), .release);
                }
                restore_on_error = false;
                if (!self.startDevice()) {
                    self.state.store(@backingInt(State.stopped), .release);
                    return error.AudioDeviceUnavailable;
                }
            },
            .stop => self.stop(),
            .mode => {
                if (r.a < 0 or r.a > 3) return error.InvalidMode;
                self.mode = @fromBackingInt(@intCast(r.a));
                if (self.scene) |scene| self.withdrawSceneFollow(scene) else self.discardFollow();
            },
            .crossfade => {
                if (r.a < 0 or r.a > 60000) return error.InvalidDuration;
                self.setCrossfade(@intCast(r.a));
            },
            .soundstage => self.soundstage = r.a != 0,
            .mix_hints => self.mix_hints = r.mix_hints,
            .separator => {
                if (ios_host_session and self.ios_separator_bound.load(.acquire)) return error.DecoderActive;
                if (r.a < 0 or r.a > 1) return error.InvalidSeparatorLane;
                if (r.b < 0 or r.b > 1) return error.InvalidInference;
                const lane: usize = @intCast(r.a);
                if (r.separator_model == null) self.wide_voice_enabled[lane].store(false, .release);
                if (self.wide != null and r.separator_model != null) {
                    if (self.wide.?.stereo_fronts == null) return error.StereoProcessingUnavailable;
                    // Keep the zero-latency lookahead optimization for verified
                    // stereo. All other material can use the normal DSP graph.
                    if (r.b == 1 and self.rate == separator.sample_rate and
                        self.separator_node == null and self.incoming_separator_node == null and
                        self.wide_voice_source_eligible.load(.acquire))
                        return self.openWideVoice(lane, r.separator_model.?);
                }
                const slot = if (r.a == 0) &self.separator_node else &self.incoming_separator_node;
                const previous = slot.*;
                const next = if (r.separator_model) |model| try self.openSeparator(model) else null;
                slot.* = next;
                self.paired_separator = r.b != 0;
                self.wide_model_ready.store(self.separator_node != null and (!self.paired_separator or self.incoming_separator_node != null), .release);
                if (previous) |old| old.release();
            },
            .ios_separator_pair => {
                if (!ios_host_session or self.headless) return error.InvalidPlatform;
                r.b = 0;
                const first = r.separator_model;
                const second = r.separator_incoming_model;
                if ((first == null) != (second == null)) return error.InvalidInference;
                if (first == null) {
                    if (!self.ios_separator_bound.load(.acquire)) return;
                    // Soft pause and EOF with a pending tail are not graph
                    // retirement boundaries. Wait for explicit stop or real
                    // native idle; don't discard audio held in alignment.
                    if (self.device_running or !self.finished.load(.acquire) or
                        self.current != null or self.stream_worker != null or
                        self.scene != null or self.follow_stream != null)
                        return error.DecoderActive;
                    self.ios_separator_bound.store(false, .release);
                    self.ios_separator_graph.store(false, .release);
                    self.paired_separator = false;
                    self.wide_model_ready.store(false, .release);
                    if (self.separator_node) |node| node.release();
                    if (self.incoming_separator_node) |node| node.release();
                    self.separator_node = null;
                    self.incoming_separator_node = null;
                } else {
                    if (self.wide != null) return error.StereoProcessingUnavailable;
                    if (self.ios_separator_bound.load(.acquire)) return;
                    if (self.separator_node != null or self.incoming_separator_node != null)
                        return error.InvalidInference;
                    const primary = try self.openSeparator(first.?);
                    // Each bit records transfer on successful native wrapper
                    // creation, including a partial pair on failure. Only
                    // release a transferred model through its native owner.
                    r.b = 1;
                    errdefer primary.release();
                    const incoming = try self.openSeparator(second.?);
                    r.b = 3;
                    self.separator_node = primary;
                    self.incoming_separator_node = incoming;
                    self.paired_separator = true;
                    self.wide_model_ready.store(true, .release);
                    self.ios_separator_bound.store(true, .release);
                }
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
                const index = std.math.cast(usize, r.a) orelse return error.InvalidIndex;
                if (!self.queue.setGain(index, r.value)) return error.InvalidIndex;
                self.refreshGain();
            },
            .silence => {
                if (!std.math.isFinite(r.value) or r.b < 0 or r.b > 60000) return error.InvalidSilence;
                const enabled = r.a != 0;
                const threshold = std.math.pow(f32, 10, std.math.clamp(r.value, -120, 0) / 20);
                const milliseconds: u32 = @intCast(r.b);
                self.silence_update_pending = self.silence_update_pending or
                    self.silence_enabled != enabled or self.silence_threshold != threshold or self.silence_ms != milliseconds;
                self.silence_enabled = enabled;
                self.silence_threshold = threshold;
                self.silence_ms = milliseconds;
            },
            .metadata => r.bytes = try self.allocator.dupe(u8, if (self.generation.load(.acquire) != self.sequence and self.previous_metadata.len != 0) self.previous_metadata else self.metadata),
            .output_route => {
                const config = if (r.output_route) |requested| try StoredRoute.init(requested, self.rate) else null;
                try self.replaceOutput(config);
                self.preferred_route = config;
                self.refreshDesktopHeadphones();
            },
            .desktop_headphones => {
                const enabled = r.a != 0;
                if (enabled != self.desktop_spatial_requested)
                    self.headphone_discontinuity.store(true, .release);
                self.desktop_spatial_requested = enabled;
                if (self.desktop_spatial_requested) self.refreshDesktopHeadphones() else {
                    self.desktop_spatial_gate.store(false, .release);
                }
            },
            .suspend_ios_output => {
                if (!ios_host_session or self.headless) return error.OutputRouteUnavailable;
                // The system can suspend the AudioUnit before a fade callback.
                // Keep the program/decoders; only park and re-arm the fade-in.
                self.setPaused(true);
                self.stopDevice();
                self.render_paused = true;
                self.ramp = .{ .value = 0, .target = 0 };
                self.presented_overlap.invalidate();
                if (self.state.load(.acquire) != @backingInt(State.stopped))
                    self.state.store(@backingInt(State.paused), .release);
            },
            .headphone_hrir => try self.replaceHeadphone(r.headphone_hrir, r.prewarm_android_hrir),
            .ios_headphones => {
                if (r.a < 0 or r.a > 3) return error.InvalidMode;
                try self.setIosHeadphoneRoute(@intCast(r.a), r.transition_id);
            },
            .joc_asset => try self.replaceJocAsset(r.joc_asset),
            .separator_stats => {
                if (r.a < 0 or r.a > 1) return error.InvalidSeparatorLane;
                const out = r.separator_stats orelse return;
                const regular = if (r.a == 0) self.separator_node else self.incoming_separator_node;
                const current = regular orelse self.wide_voices[@intCast(r.a)].load(.acquire);
                if (current) |node| {
                    out.* = node.stats();
                    r.b = 1;
                }
            },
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
    fn configureSilence(self: *Engine) !void {
        const frames = @as(u64, self.silence_ms) * self.rate / 1000;
        const next = if (self.silence_enabled and self.wide == null)
            try dsp.Silence.init(self.allocator, self.silence_threshold, @intCast(frames), 2)
        else
            null;
        if (self.silence) |*filter| filter.deinit();
        self.silence = next;
        self.silence_base = self.lead_read_frame;
        self.silence_update_pending = false;
    }

    fn resetSilence(self: *Engine) !void {
        self.pcm_filtered = false;
        self.lead_read_frame = self.decoded_frames;
        try self.configureSilence();
    }

    // Only called after the old block has been consumed. The current slice
    // can alias a filter-owned buffer, including a not-yet-classified gap.
    // Flush that gap once rather than letting a configuration change drop it.
    fn silenceBoundary(self: *Engine) !bool {
        self.pcm_filtered = false;
        if (!self.silence_update_pending) return false;
        if (self.silence) |*old| {
            const end = self.silence_base +| old.input_frames;
            const pending = old.pending.items;
            self.lead_read_frame = end -| (pending.len / 2);
            if (pending.len != 0) {
                self.pcm = pending;
                self.pcm_offset = 0;
                old.pending.clearRetainingCapacity();
                return true;
            }
        }
        self.pcm = &.{};
        self.pcm_offset = 0;
        try self.configureSilence();
        return false;
    }

    fn filterLeadBlock(self: *Engine) !void {
        if (self.silence) |*filter| {
            if (filter.input_frames == 0) self.silence_base = self.lead_read_frame;
            self.pcm = try filter.process(self.pcm);
            self.pcm_filtered = true;
        }
    }
    fn nextProgramIdentity(self: *Engine) u32 {
        self.program_id_counter = if (self.program_id_counter == program_presentation.max_identity) 1 else self.program_id_counter + 1;
        return self.program_id_counter;
    }

    fn beginProgramSuccessor(self: *Engine) void {
        self.program_successors.preparing = self.nextProgramIdentity();
        self.published_successors.store(self.program_successors.encode(), .release);
    }

    fn commitProgramSuccessor(self: *Engine) void {
        const next = self.program_successors.preparing;
        self.program_lead_id = if (next != 0) next else self.nextProgramIdentity();
        // Already-queued blends for this actual promotion remain valid.
        self.program_successors = .{ .committed = next };
        self.published_successors.store(self.program_successors.encode(), .release);
    }

    fn discardFollow(self: *Engine) void {
        self.program_successors.preparing = 0;
        self.published_successors.store(self.program_successors.encode(), .release);
        if (self.follow != null or self.follow_stream != null or self.follow_index != null)
            self.wide_voice_next_frame += 1;
        self.scene_exit_to_pcm.store(false, .release);
        if (self.follow_stream) |stream| stream.deinit();
        self.follow_stream = null;
        if (self.follow) |*follow| follow.deinit();
        self.follow = null;
        if (self.next_edge) |edge| edge.destroy();
        self.next_edge = null;
        self.legacy_next_edge = null;
        self.compatibility_next_unavailable = false;
        self.legacy_scene_follow = null;
        self.local_scene_candidate = null;
        self.follow_index = null;
        self.follow_transition = 0;
        self.follow_frames = 0;
        self.follow_cursor.reset(0);
        self.wide_follow_pitch.reset();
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
        self.wide_lead_pitch.reset();
    }
    fn refreshGain(self: *Engine) void {
        if (self.queue.selected) |index| if (self.current) |*current| {
            self.current_gain = self.entryGain(self.queue.entries.items[index], current);
        };
        if (self.follow_index) |index| if (self.follow) |*follow| {
            self.follow_gain = self.entryGain(self.queue.entries.items[index], follow);
        };
        if (self.scene) |scene| {
            scene.primary.lane.setGain(if (self.stream_worker) |remote| self.remoteGain(remote) else if (self.queue.selected != null) self.current_gain else if (self.current) |*current| self.entryGain(.{ .item = .{ .path = "" } }, current) else 1);
            if (scene.prepared) |slot| slot.lane.setGain(if (self.follow_stream) |remote| self.remoteGain(remote) else self.follow_gain);
        }
    }
    fn fillWatermark(self: *const Engine) usize {
        return @min(self.output.data.len - 512, @max(1, @as(usize, self.rate) / 3));
    }
    fn signalOutputConsumed(self: *Engine, count: usize) void {
        // Refill in bursts instead of waking on every render period. The
        // callback is the single reader, and only this worker can refill it.
        const target = self.fillWatermark();
        const low = target - @min(target / 4, 2048);
        const remaining = self.output.available();
        if (remaining < low and remaining + count >= low)
            self.work_ready.notify();
    }
    fn signalStreamSpace(self: *Engine) void {
        if (self.stream_worker) |stream| stream.space_ready.notify();
        if (self.follow_stream) |stream| stream.space_ready.notify();
    }
    fn worker(self: *Engine) void {
        engine_control.enterWorker();
        defer engine_control.leaveWorker();
        while (self.alive) {
            const ticket = self.work_ready.ticket();
            if (self.request.swap(null, .acquire)) |r| {
                result: {
                    if (self.headless) self.manual_render_lock.lockUncancelable(control_io);
                    defer if (self.headless) self.manual_render_lock.unlock(control_io);
                    self.handle(r) catch |err| {
                        self.last_error.store(@intFromError(err), .release);
                        if (ios_host_session) fa_ios_log_worker_stage(2, @errorName(err).ptr);
                        break :result;
                    };
                    r.success = true;
                }
                r.done.store(true, .release);
                self.request_done.notify();
            }
            if (!self.alive) break;
            self.serviceOutputRoute();
            self.serviceOutputTransport();
            self.updateOutputDelay();
            self.refreshGraph();
            self.attachProgram();
            self.feedWideVoice();
            self.updateIosMediaReady();
            if (self.scene != null) {
                const wait = self.pumpScene() catch |err| failed: {
                    self.last_error.store(@intFromError(err), .release);
                    if (ios_host_session and !self.source_failed.load(.acquire)) fa_ios_log_worker_stage(3, @errorName(err).ptr);
                    self.source_failed.store(true, .release);
                    self.scene.?.primary.lane.producer_finished.store(true, .release);
                    break :failed true;
                };
                self.signalStreamSpace();
                if (wait) {
                    self.updateIosMediaReady();
                    self.waitForWork(ticket);
                }
                continue;
            }
            if ((self.current == null and self.stream_worker == null) or self.finished.load(.acquire) or self.output.available() >= self.fillWatermark()) {
                self.waitForWork(ticket);
                continue;
            }
            const needs_event = if (self.wide != null)
                self.pumpWide() catch |err| failed: {
                    if (ios_host_session and !self.source_failed.load(.acquire)) fa_ios_log_worker_stage(4, @errorName(err).ptr);
                    if (ios_host_session) self.source_failed.store(true, .release);
                    if (self.stream_worker) |stream| if (stream.remote != null) self.source_failed.store(true, .release);
                    self.last_error.store(@intFromError(err), .release);
                    self.closeDecoders();
                    self.finished.store(true, .release);
                    break :failed false;
                }
            else if (self.stream_worker != null)
                self.pumpStream() catch |err| failed: {
                    if (ios_host_session and !self.source_failed.load(.acquire)) fa_ios_log_worker_stage(5, @errorName(err).ptr);
                    if (self.stream_worker.?.remote != null) self.source_failed.store(true, .release);
                    self.last_error.store(@intFromError(err), .release);
                    self.closeDecoders();
                    self.finished.store(true, .release);
                    self.state.store(@backingInt(State.stopped), .release);
                    break :failed false;
                }
            else
                self.pump() catch |err| failed: {
                    if (ios_host_session and !self.source_failed.load(.acquire)) fa_ios_log_worker_stage(6, @errorName(err).ptr);
                    if (ios_host_session) self.source_failed.store(true, .release);
                    self.last_error.store(@intFromError(err), .release);
                    self.finished.store(true, .release);
                    self.closeDecoders();
                    break :failed false;
                };
            self.signalStreamSpace();
            if (needs_event) {
                self.updateIosMediaReady();
                self.waitForWork(ticket);
            }
        }
    }
    fn refreshGraph(self: *Engine) void {
        self.render_graph.collect();
        const pair_ready = self.paired_separator and self.separator_node != null and self.incoming_separator_node != null;
        self.wide_model_ready.store(pair_ready or (!self.paired_separator and self.separator_node != null), .release);
        const singing = self.render_nodes.stems.gain[0].load(.acquire) != @as(u32, @bitCast(@as(f32, 1)));
        const needs_stems = self.soundstage and self.crossfade_ms != 0 and self.mix_hints != null and
            !automix.MixStyle.read(self.mix_hints.?[9]).usesOriginalPcm();
        // Dropping a paired graph on cancel would also drop the outgoing
        // samples in its alignment delay. Retain it until the bus resets
        // or the callback reports that its media and latency are drained.
        if (self.finished.load(.acquire) and self.state.load(.acquire) == @backingInt(State.stopped))
            self.keep_paired_program = false;
        const keep = self.keep_paired_program and self.render_separator == self.separator_node and
            self.render_incoming_separator == self.incoming_separator_node;
        const native_ios_pair = ios_host_session and self.ios_separator_bound.load(.acquire);
        const next = if (pair_ready and ((self.wide == null and !native_ios_pair) or singing or needs_stems or keep))
            self.incoming_separator_node
        else
            null;
        const lead = if (!self.paired_separator or next != null) self.separator_node else null;
        const enabled = lead != null or (self.wide == null and self.equalizer_settings.load(.acquire) != 0);
        const layout: graph.Layout = if (lead != null) self.programLayout() else .stereo;
        const shape_changed = !layout.eql(&self.render_nodes.source_layout);
        if (!shape_changed and enabled == self.render_eq_enabled and self.render_separator == lead and self.render_incoming_separator == next) {
            self.keep_paired_program = next != null;
            return;
        }
        const previous = self.render_nodes.source_layout;
        self.render_nodes.source_layout = layout;
        const maybe_plan = if (next) |incoming|
            self.render_nodes.compileSeparated(self.allocator, self.rate, lead.?, incoming)
        else
            self.render_nodes.compile(self.allocator, self.rate, enabled, lead);
        const plan = maybe_plan catch |err| {
            self.render_nodes.source_layout = previous;
            self.last_error.store(@intFromError(err), .release);
            return;
        };
        const ms = (@as(u64, plan.latency) * 1000 + self.rate - 1) / self.rate;
        self.stereo_latency_ms.store(@intCast(ms), .release);
        self.neutral_inputs = plan.neutral_inputs;
        self.render_graph.publish(plan);
        // A stopped Android device no longer has a callback to acknowledge
        // replacement. Only use this handoff after explicit stop emptied
        // the program; a soft pause can still own alignment history.
        if (park_native_output and !self.headless and !self.device_running and
            self.finished.load(.acquire) and self.state.load(.acquire) == @backingInt(State.stopped))
        {
            self.last_render_plan = null;
            _ = self.render_graph.atBlockBoundary();
            self.render_graph.collect();
        }
        self.render_eq_enabled = enabled;
        self.render_separator = lead;
        self.render_incoming_separator = next;
        if (ios_host_session) self.ios_separator_graph.store(native_ios_pair and next != null, .release);
        self.keep_paired_program = next != null;
    }
    fn openSeparator(self: *Engine, model: separator.Model) !*Async {
        const processor = try separator.Separator.create(self.allocator, model);
        errdefer self.allocator.destroy(processor);
        const node = try Async.create(self.allocator, processor.kernel(), 16384, 32768);
        node.voice_target = &self.render_nodes.stems.gain[0];
        return node;
    }
    fn separatorLatency(rate: u32) usize {
        // Include space for both compiler-inserted SRC edges and their FIR lookahead.
        const delay = @import("nodes/time_stretch.zig").stem_delay_ms;
        return @as(usize, rate) * (16384 + 128) / separator.sample_rate + @as(usize, rate) * delay / 1000 + 128;
    }
    /// Actual latency of the selected software playback graph, available
    /// before the first presentation packet (including paused SyncPlay).
    pub fn processingLatencyMs(self: *const Engine) u32 {
        return self.stereo_latency_ms.load(.acquire);
    }

    pub fn setStemGain(self: *Engine, stem: usize, gain: f32) bool {
        if (stem >= self.render_nodes.stems.gain.len or !std.math.isFinite(gain) or gain < 0 or gain > 4) return false;
        // Authored Scene layouts have no channel-domain vocal contract.
        // Do not report success for an unavailable adjustment on the current
        // track. Unity always clears a setting, and AutoMix can still process
        // an ordinary lane independently.
        if (gain != 1 and self.current_authored_stem.load(.acquire)) return false;
        if (self.wide_active.load(.acquire) and !self.wide_model_ready.load(.acquire) and gain != 1 and (stem != 0 or
            !self.wide_voice_source_eligible.load(.acquire) or !self.wide_voice_enabled[0].load(.acquire))) return false;
        self.render_nodes.stems.gain[stem].store(@bitCast(gain), .release);
        if (stem == 0) self.work_ready.notify();
        return true;
    }

    fn openWideVoice(self: *Engine, lane: usize, model: separator.Model) !void {
        if (self.rate != separator.sample_rate) return error.WideVoiceRequires48k;
        if (self.wide.?.stereo_fronts == null) return error.StereoProcessingUnavailable;
        if (!self.wide_voice_source_eligible.load(.acquire)) return error.WideVoiceSourceNotNativeStereo;
        if (model.infer == null or model.close == null) return error.InvalidInference;
        if (self.wide_voices[lane].load(.acquire)) |existing| {
            // A fresh equivalent runtime may be supplied on re-enable; the
            // existing slot and its original model stay stable until destroy.
            const selected: *const separator.Separator = @ptrCast(@alignCast(existing.kernel.context));
            if (selected.model.context != model.context) {
                engine_control.enterCallback();
                defer engine_control.leaveCallback();
                model.close.?(model.context);
            }
        } else {
            const processor = try separator.Separator.create(self.allocator, model);
            errdefer self.allocator.destroy(processor);
            processor.vocal_only = true;
            const voice = try Async.createLookahead(self.allocator, processor.kernel(), &self.render_nodes.stems.gain[0], &self.wide_voice_enabled[lane]);
            self.wide_voices[lane].store(voice, .release);
        }
        self.wide_voice_enabled[lane].store(true, .release);
    }

    fn wideVoiceEpoch(frame: Frame, lane: usize) u64 {
        const identity = if (lane == 0) frame.lead_identity else frame.incoming_identity;
        return if (identity != 0) identity else frame.generation;
    }

    fn feedWideVoice(self: *Engine) void {
        const program = self.wide orelse return;
        const fronts = program.stereo_fronts orelse return;
        if (self.scene != null or self.rate != separator.sample_rate or
            self.render_nodes.stems.gain[0].load(.acquire) == @as(u32, @bitCast(@as(f32, 1)))) return;
        // Both rings have the same committed write extent. Render may advance
        // the PCM read cursor before metadata or vice versa during snapshots;
        // consume only the intersection of the two absolute-index views.
        const meta = self.output.peekForProducer();
        const pcm = program.pcm.peekForProducer();
        const offset = pcm.start -% meta.start;
        const meta_skip = if (offset <= meta.len()) offset else 0;
        const pcm_skip = if (offset <= meta.len()) 0 else meta.start -% pcm.start;
        if (pcm_skip > pcm.len()) return;
        const available = @min(meta.len() - meta_skip, pcm.len() - pcm_skip);
        if (available == 0) return;
        const end_frame = meta.at(meta_skip + available - 1).wide_voice_frame;
        if (end_frame <= self.wide_voice_sent) return;
        // Align the pending window once instead of walking all queued history
        // per decoder burst. Sequence discontinuities preserve ordering.
        var begin: usize = 0;
        var last = available;
        while (begin < last) {
            const mid = begin + (last - begin) / 2;
            if (meta.at(meta_skip + mid).wide_voice_frame <= self.wide_voice_sent)
                begin = mid + 1
            else
                last = mid;
        }
        const AsyncInput = @import("graph/async.zig").Async.LookaheadInput;
        for (&self.wide_voices, 0..) |*slot, lane| {
            const node = slot.load(.acquire) orelse continue;
            if (!self.wide_voice_enabled[lane].load(.acquire)) continue;
            var batch: [graph.block_frames]AsyncInput = undefined;
            var count: usize = 0;
            for (begin..available) |i| {
                const meta_frame = meta.at(i + meta_skip);
                const allowed: u2 = @as(u2, 1) << @as(u1, @intCast(lane));
                if (meta_frame.wide_voice_frame <= self.wide_voice_sent or meta_frame.wide_voice_mask & allowed == 0) continue;
                const samples = pcm.at(i + pcm_skip);
                const base = lane * program.channels;
                batch[count] = .{
                    .frame = meta_frame.wide_voice_frame,
                    .epoch = wideVoiceEpoch(meta_frame, lane),
                    .sample = .{ samples[base + fronts[0]], samples[base + fronts[1]] },
                    .reset = false,
                };
                count += 1;
                if (count == batch.len) {
                    node.submitLookahead(&batch);
                    count = 0;
                }
            }
            if (count != 0) node.submitLookahead(batch[0..count]);
        }
        self.wide_voice_sent = end_frame;
    }

    pub fn presentationClock(self: *const Engine) ?clock.Point {
        return self.graph_clock.read();
    }
    pub fn iosPresentedTransition(self: *const Engine) ?IosPresentedTransition {
        if (!ios_host_session or self.headless) return null;
        const revision = self.ios_media_revision.load(.acquire);
        if (revision == 0) return null;
        // Clock and occurrence come from one render seqlock. Reading the
        // existing legacy ID separately can straddle a render sample,
        // especially as Scene and Program publish that legacy ID in
        // different orders. Pause retains a real already-presented handoff.
        const rendered = self.graph_clock.readTagged() orelse return null;
        if (rendered.transition_id == 0 or self.generation.load(.acquire) != rendered.point.generation or
            self.ios_media_revision.load(.acquire) != revision) return null;
        return .{
            .transition_id = rendered.transition_id,
            .media_revision = revision,
            .point = rendered.point,
            .device_clock = @intFromBool(rendered.backend_queue_clock),
        };
    }

    /// Same delayed PCM frame as the primary presentation clock. No point is
    /// published from a prepared (not-yet-mixed) target or authored scene.
    pub fn presentedOverlap(self: *const Engine) ?clock.OverlapPoint {
        if (self.paused.load(.acquire)) return null;
        const presented = self.presented_overlap.readTagged() orelse return null;
        const accepted = program_presentation.Successors.decode(self.published_successors.load(.acquire));
        if (!accepted.accepts(presented.successor)) return null;
        const point = presented.point;
        const now = c.fa_monotonic_ns();
        if (now -| point.render_time_ns > 200 * std.time.ns_per_ms or
            point.generation != self.generation.load(.acquire)) return null;
        var output = point;
        output.observed_time_ns = now;
        return output;
    }
    fn pumpStream(self: *Engine) !bool {
        const stream = self.stream_worker.?;
        if (self.handoff_ready) {
            if (self.generation.load(.acquire) != self.sequence) return true;
            if (self.promoteFollowStream() or try self.finishRemoteTransition(stream)) return false;
            self.handoff_ready = false;
        }
        if (!try self.ensureStreamReady(stream)) return true;
        if (self.scene != null) return false;
        if (!self.lead_stretch and self.pcm_offset >= self.pcm.len) {
            if (!try self.silenceBoundary()) {
                const count = try self.takeRemoteLead(stream, &self.stream_buffer);
                if (count == 0) return self.endStream(stream);
                self.pcm = self.stream_buffer[0..count];
                self.pcm_offset = 0;
                try self.filterLeadBlock();
            }
        }
        const count = if (self.lead_stretch) 512 else @min(512, (self.pcm.len - self.pcm_offset) / 2);
        var records: [512]Frame = undefined;
        const gain = if (!self.gain_enabled) 1 else if (stream.remote == null) self.stream_gain else dsp.gain((if (self.album_gain) stream.album_gain_db else null) orelse stream.track_gain_db orelse 0);
        var produced: usize = 0;
        while (produced < count) : (produced += 1) {
            const sample = (try self.nextLead(stream)) orelse break;
            const transition = if (stream.remote != null) try self.readTransition(self.stream_duration * self.rate / 1000) else Transition{};
            self.advanceLead();
            records[produced] = .{ .pcm = .{ sample[0] * gain, sample[1] * gain }, .transition = transition, .adapted = self.adaptedSignal(transition), .media_us = self.decoded_frames * 1000000 / self.rate, .duration = self.stream_duration, .generation = self.sequence, .index = self.stream_index, .transition_id = self.active_transition, .lead_identity = self.program_lead_id, .incoming_identity = self.program_successors.preparing };
            if (self.handoff_ready) {
                produced += 1;
                break;
            }
        }
        _ = self.output.push(records[0..produced]);
        if (produced == 0 and self.lead_stretch) {
            if (self.lead_eof != null) return self.endStream(stream);
            return true;
        }
        return false;
    }
    fn ensureStreamReady(self: *Engine, stream: *@import("nodes/stream_decoder.zig").Worker) !bool {
        if (!self.stream_ready) {
            const rate = stream.rate.load(.acquire);
            if (rate == 0) {
                if (stream.done.load(.acquire)) return error.StreamDecodeFailed;
                return false;
            }
            if (self.stream_duration == 0) {
                const base = if (stream.remote.?.seek_ms == 0 and stream.duration_ms != 0) self.position.load(.acquire) else 0;
                self.stream_duration = base + stream.duration_ms;
                if (self.headless) self.manual_render_lock.lockUncancelable(control_io);
                self.publishMedia(null, self.stream_duration, null);
                if (self.headless) self.manual_render_lock.unlock(control_io);
            }
            if (stream.metadata.len > 0) {
                self.allocator.free(self.metadata);
                self.metadata = self.takeStreamMetadata(stream);
            }
            self.decoded_frames = self.position.load(.acquire) * rate / 1000;
            self.openRemoteScene(stream);
            try self.resetSilence();
            if (!self.startDevice()) return error.AudioDeviceUnavailable;
            self.stream_ready = true;
        }
        return true;
    }

    fn endStream(self: *Engine, stream: *@import("nodes/stream_decoder.zig").Worker) !bool {
        const done = stream.done.load(.acquire);
        if (self.lead_edge) |edge| {
            if (self.legacy_lead_edge == null) try self.fillEdge(edge, stream, 0);
        }
        if (stream.pcm.available() != 0) return false;
        if (!done) return true;
        if (stream.failed.load(.acquire)) {
            if (stream.remote != null) self.source_failed.store(true, .release);
            self.last_error.store(@intFromError(error.StreamDecodeFailed), .release);
        } else if (stream.remote != null) {
            if (self.generation.load(.acquire) != self.sequence) return true;
            if (self.promoteFollowStream()) return false;
            if (try self.finishRemoteTransition(stream)) return false;
        }
        self.finished.store(true, .release);
        stream.deinit();
        if (self.lead_edge) |edge| edge.destroy();
        self.lead_edge = null;
        self.legacy_lead_edge = null;
        self.stream_worker = null;
        return false;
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
    fn closeScene(self: *Engine) void {
        if (self.scene) |scene| scene.destroy();
        self.audible_scene.store(null, .release);
        self.scene = null;
        self.legacy_scene_primary = null;
        self.legacy_scene_follow = null;
        self.scene_wait_for_pcm.store(false, .release);
        self.scene_drained.store(false, .release);
        self.scene_exit_to_pcm.store(false, .release);
    }

    // Transfer the existing leases, SRC phase and renderer history when DSP
    // is enabled mid-track. Leave an in-flight fade or recovery in Pair.
    fn attachProgram(self: *Engine) void {
        const session = self.scene orelse return;
        if (!self.needsProgram(session.primary.ordinary_program) or session.overlapActive() or self.scene_wait_for_pcm.load(.acquire) or
            self.scene_drained.load(.acquire)) return;
        if (self.headless) self.manual_render_lock.lockUncancelable(control_io);
        defer if (self.headless) self.manual_render_lock.unlock(control_io);
        const restart = self.device_running;
        if (restart) self.stopDevice();
        defer if (restart and !self.startDevice()) {
            self.last_error.store(@intFromError(error.AudioDeviceUnavailable), .release);
        };
        if (self.scene_drained.load(.acquire) or session.overlapActive()) return;
        self.adoptScenePromotion(session);
        _ = session.activatePending();
        self.collectRejectedScene(session);
        const successor = session.splitPreparedForProgram() catch |err| {
            self.last_error.store(@intFromError(err), .release);
            return;
        };
        if (successor) |next| {
            // Preserve an existing identity. Any newly adopted Scene
            // successor needs one before its first Program queue record.
            if (self.program_successors.preparing == 0) self.beginProgramSuccessor();
            self.next_edge = next;
            self.legacy_next_edge = self.legacy_scene_follow;
            self.legacy_scene_follow = null;
            self.local_scene_candidate = null;
            self.remote_follow_attached = false;
            resetEdgeGain(&next.primary.lane);
        }
        self.audible_scene.store(null, .release);
        self.scene = null;
        self.lead_edge = session;
        self.legacy_lead_edge = self.legacy_scene_primary;
        self.legacy_scene_primary = null;
        resetEdgeGain(&session.primary.lane);
        self.decoded_frames = if (self.graph_clock.read()) |point|
            point.media_time_us * self.rate / 1000000 + 1
        else
            self.position.load(.acquire) * self.rate / 1000;
        self.resetSilence() catch |err| {
            self.last_error.store(@intFromError(err), .release);
        };
        session.edge_frame = self.graph_frame;
        self.reset_graph.store(true, .release);
    }

    fn resetEdgeGain(lane: *@import("spatial/presentation.zig").Lane) void {
        lane.setGain(1);
        lane.gain_initialized = false;
        lane.gain = .{};
    }

    fn needsProgram(self: *const Engine, ordinary: bool) bool {
        if (self.crossfade_ms != 0 and self.soundstage) return true;
        // Ordinary files used these Program controls before Scene adoption.
        // Do not newly send an authored lane into the stereo Program only
        // because an ordinary-only control is enabled.
        return ordinary and (self.neutral_inputs.count() != 0 or self.silence_enabled or self.singPitch() != 1 or
            (if (self.wide == null) self.equalizer_settings.load(.acquire) != 0 else self.wide_voice_enabled[0].load(.acquire) or self.wide_voice_enabled[1].load(.acquire)));
    }

    fn provenSceneStereoFronts(self: *const Engine, slot: *const scenes.Slot) bool {
        const wide = self.wide orelse return false;
        const source = slot.queue.limits.format;
        return slot.ordinary_program and wide.stereo_fronts != null and slot.speakers.layout.eql(&wide.layout) and
            source == .pcm and source.pcm.frontStereo();
    }

    fn sceneSignal(format: @import("decode/block.zig").Format) SceneSignal {
        return switch (format) {
            .objects => .objects,
            .ambisonics => .ambisonics,
            .pcm, .channel_bed => .pcm,
        };
    }

    fn adaptedSignal(self: *const Engine, transition: Transition) ?AdaptedEdge {
        const lead = self.lead_edge;
        const follow = if (transition.mix >= 0) self.next_edge else null;
        const edge = lead orelse follow orelse return null;
        return .{
            .signal = sceneSignal(edge.primary.queue.limits.format),
            .preserved_lanes = .{
                lead != null and !lead.?.primary.ordinary_program,
                follow != null and !follow.?.primary.ordinary_program,
            },
            .guard = (lead != null and lead.?.primary.lane.track.needsPeakGuard()) or
                (follow != null and follow.?.primary.lane.track.needsPeakGuard()) or transition.mix >= 0,
        };
    }

    // An offer is immutable even after the worker has been directed to its
    // PCM ring. Never offer it to a second scene on fallback or promotion.
    fn pendingSceneOffer(stream: *const StreamWorker) ?StreamWorker.SceneCandidate {
        return if (stream.decided.load(.acquire)) null else stream.sceneCandidate();
    }

    const CompatibilityCursor = struct {
        next_frame: u64 = 0,
        pending: []const f32 = &.{},
        edge_offset: usize = 0,
        edge_len: usize = 0,

        fn feed(cursor: *CompatibilityCursor, slot: *scenes.Slot, local: ?*decoder.Decoder, remote: ?*StreamWorker) !bool {
            if (slot.lane.producer_finished.load(.acquire) or !slot.queue.canPush()) return false;
            const layout = slot.queue.limits.format.pcm;
            const channels = layout.channels();
            var scratch: [4 * graph.block_frames * max_channels]f32 = undefined;
            const samples = if (remote) |stream| ready: {
                const max_frames = @min(slot.queue.limits.max_frames, scratch.len / channels);
                const complete = @min(stream.pcm.available() / channels, max_frames) * channels;
                const count = stream.pcm.pop(scratch[0..complete]);
                if (count != 0) stream.space_ready.notify();
                if (count == 0 and (!stream.done.load(.acquire) or stream.pcm.available() >= channels)) return false;
                break :ready scratch[0..count];
            } else ready: {
                if (cursor.pending.len == 0) cursor.pending = try (local orelse return error.MissingPcmSource).read();
                if (cursor.pending.len % channels != 0) return error.InvalidTrackSlice;
                const count = @min(cursor.pending.len, slot.queue.limits.max_frames * channels);
                const data = cursor.pending[0..count];
                cursor.pending = cursor.pending[count..];
                break :ready data;
            };
            if (samples.len == 0) {
                slot.lane.producer_finished.store(true, .release);
                return false;
            }
            const frames = samples.len / channels;
            try slot.queue.tryPushTagged(slot.lane.accepted_generation, .{
                .sample_rate = slot.queue.limits.sample_rate,
                .first_media_frame = cursor.next_frame,
                .frames = frames,
                .payload = .{ .pcm = .{ .layout = layout, .interleaved = samples } },
            });
            cursor.next_frame += frames;
            return true;
        }
    };

    fn edgeContext(self: *Engine) graph.CompileContext {
        return .{
            .output_format = .{ .sample_rate = self.rate, .layout = self.programLayout() },
            .spatial_enabled = self.softwareHeadphoneRouteActive(),
        };
    }

    fn ordinaryProgramLane(self: *const Engine, port: usize) bool {
        const edge = if (port == 0) self.lead_edge else self.next_edge;
        return if (edge) |scene| scene.primary.ordinary_program else true;
    }

    fn wantsNeutral(self: *const Engine, port: usize) bool {
        if (!self.ordinaryProgramLane(port) or !self.neutral_inputs.isSet(port)) return false;
        // A preloaded AutoMix model sleeps until the same warmup interval
        // used by the stem control lane. Preserve the dry spatial path at unity.
        if (self.render_incoming_separator == null or
            self.render_nodes.stems.gain[0].load(.acquire) != @as(u32, @bitCast(@as(f32, 1)))) return true;
        const hints = self.mix_hints orelse return false;
        if (automix.MixStyle.read(hints[9]).usesOriginalPcm()) return false;
        if (self.automation) |plan| return plan.end - plan.start > self.rate and
            (port == 1 or self.decoded_frames + self.rate / 2 + graph.block_frames >= plan.start);
        return port == 1 and self.soundstage;
    }

    fn compatibilityCursor(self: *Engine, port: usize) *?CompatibilityCursor {
        return if (port == 0) &self.legacy_lead_edge else &self.legacy_next_edge;
    }

    fn readEdge(self: *Engine, session: *scenes.Session, local: ?*decoder.Decoder, port: usize) ![]const f32 {
        const slot = session.primary;
        // A model can consume neutral ordinary PCM after this edge. Its
        // warmup must never turn an authored presentation into speaker PCM.
        const mix: graph.Mix = if (slot.ordinary_program) .neutral else .presentation;
        while (true) {
            // Authored Program PCM is constructed ahead of the callback. Its
        // exact hardware packet is not yet known, so use real observed pose.
        const count = try slot.pullEdgeWithTime(self.edgeContext(), mix, session.edge_frame, .{ .observed = c.fa_monotonic_ns() }, &session.edge_pcm);
            if (count != 0) {
                session.edge_frame += count / self.programLayout().channels();
                return session.edge_pcm[0..count];
            }
            if (self.compatibilityCursor(port).*) |*legacy| {
                const remote = if (port == 0) self.stream_worker else self.follow_stream;
                if (!try legacy.feed(slot, local, remote)) return &.{};
                continue;
            }
            const source = local orelse return &.{};
            if (slot.lane.producer_finished.load(.acquire)) return &.{};
            if (try source.readBlock()) |block| {
                try slot.queue.tryPushTagged(slot.lane.accepted_generation, block);
            } else slot.lane.producer_finished.store(true, .release);
        }
    }

    fn readLocal(self: *Engine, source: *decoder.Decoder, port: usize) ![]const f32 {
        const edge = if (port == 0) self.lead_edge else self.next_edge;
        return if (edge) |session| self.readEdge(session, source, port) else source.read();
    }

    // A remote typed decoder only writes its scene queue. Reuse its idle
    // PCM ring for the adapted edge, including the AutoMix preroll reserve.
    fn takeRemoteLead(self: *Engine, stream: *StreamWorker, buffer: []f32) !usize {
        return self.takeRemoteEdge(stream, 0, buffer);
    }

    fn takeRemoteEdge(self: *Engine, stream: *StreamWorker, port: usize, buffer: []f32) !usize {
        const channels = self.programLayout().channels();
        const maybe_edge = if (port == 0) self.lead_edge else self.next_edge;
        if (maybe_edge) |edge| {
            if (self.compatibilityCursor(port).*) |*legacy| {
                // The decoder still owns the raw PCM ring; borrow its
                // processed lookahead from the Scene, never push back into
                // that ring. The cursor and its lease promote together.
                if (legacy.edge_offset == legacy.edge_len) {
                    const samples = try self.readEdge(edge, null, port);
                    legacy.edge_offset = 0;
                    legacy.edge_len = samples.len;
                }
                const count = @min(legacy.edge_len - legacy.edge_offset, buffer.len) / channels * channels;
                @memcpy(buffer[0..count], edge.edge_pcm[legacy.edge_offset..][0..count]);
                legacy.edge_offset += count;
                return count;
            }
            try self.fillEdge(edge, stream, port);
        }
        const complete = @min(stream.pcm.available(), buffer.len) / channels * channels;
        return stream.pcm.pop(buffer[0..complete]);
    }

    fn fillEdge(self: *Engine, session: *scenes.Session, stream: *StreamWorker, port: usize) !void {
        const channels = self.programLayout().channels();
        const limit = @min(stream.pcm.data.len, if (port == 0) 1024 * channels else @as(usize, self.rate) * channels);
        while (stream.pcm.available() + graph.block_frames * channels <= limit) {
            const samples = try self.readEdge(session, null, port);
            if (samples.len == 0) break;
            if (stream.pcm.push(samples) != samples.len) unreachable;
            stream.space_ready.notify();
        }
    }

    fn prepareNativeScene(self: *Engine, source: *decoder.Decoder) ?StreamWorker.SceneCandidate {
        return StreamWorker.probeScene(source, self.rate, self.joc_asset);
    }

    fn headphoneIntent(source: *const decoder.Decoder) scenes.HeadphoneIntent {
        const mode = source.iamfHeadphonesMode() orelse return .world_locked;
        return switch (@backingInt(mode)) {
            0 => .direct_stereo,
            2 => .head_locked,
            else => .world_locked,
        };
    }

    fn preparedSceneHeadphone(self: *Engine) ?*HeadphoneFilter {
        // Scene and Program both keep the installed bank (and its live pose
        // provider), even while temporarily producing dry output.
        if (self.headphone) |installed| return installed;
        const host = @import("builtin").os.tag;
        const stereo: graph.Layout = .stereo;
        if ((host == .windows or host == .macos or ios_host_session) and self.programLayout().eql(&stereo)) {
            // Prewarm while the setting is off, including when a stereo
            // output is later replaced by verified stereo headphones.
            // Merely having a prepared bank cannot make the gate true.
            return self.ensureDesktopHeadphoneFilter();
        }
        return null;
    }

    fn createPlaybackScene(self: *Engine, candidate: StreamWorker.SceneCandidate) !*scenes.Session {
        const filter = self.preparedSceneHeadphone();
        const automatic = filter != null and filter.? == self.desktop_headphone.load(.acquire);
        var config: scenes.Config = .{
            .sample_rate = self.rate,
            .layout = self.programLayout(),
            .room_strength = &self.room_strength,
            .bank = if (filter) |headphone| &headphone.bank else null,
            .allow_builtin_derived_hrir = if (filter) |headphone| !headphone.custom_hrir else true,
            .pose_provider = if (automatic and !ios_host_session) null else &self.head_pose.provider,
        };
        const session = scenes.Session.create(self.allocator, config, candidate.format, candidate.rate, self.sequence, candidate.intent, candidate.sizing) catch |err| fallback: {
            if (filter == null or (!filter.?.android_prewarmed and !automatic)) return err;
            // Optional dry-route prewarming must not prevent an otherwise
            // supported speaker scene opening (e.g. unsupported HRIR rate).
            config.bank = null;
            break :fallback try scenes.Session.create(self.allocator, config, candidate.format, candidate.rate, self.sequence, candidate.intent, candidate.sizing);
        };
        session.primary.ordinary_program = candidate.ordinary_pcm;
        return session;
    }

    fn createCompatibilityEdge(self: *Engine) !*scenes.Session {
        return self.createPlaybackScene(.{
            .format = .{ .pcm = self.programLayout() },
            .rate = self.rate,
            .intent = compatibilityIntent(self.programLayout(), self.preparedSceneHeadphone() != null),
            .sizing = .{ .frames = 4 * graph.block_frames },
            .ordinary_pcm = true,
        });
    }

    fn openCompatibilityScene(self: *Engine, duration: u64, index: i32) ?*scenes.Slot {
        // Ordinary PCM is a scene source even without a scheduled overlap.
        // Explicit DSP uses its existing producer-side Program input, which
        // still borrows the same slot, generation, gain and media cursor.
        const session = self.createCompatibilityEdge() catch |err| {
            self.last_error.store(@intFromError(err), .release);
            return null;
        };
        session.primary.duration_ms = duration;
        session.primary.queue_index = index;
        session.primary.transition_id = self.active_transition;
        const cursor: CompatibilityCursor = .{ .next_frame = self.decoded_frames };
        if (self.needsProgram(true)) {
            self.lead_edge = session;
            self.legacy_lead_edge = cursor;
            return session.primary;
        }
        self.scene = session;
        self.legacy_scene_primary = cursor;
        self.scene_duration.store(duration, .release);
        self.audible_scene.store(session, .release);
        return session.primary;
    }

    fn openScene(self: *Engine, source: *decoder.Decoder, index: i32) void {
        const candidate = self.prepareNativeScene(source) orelse {
            _ = self.openCompatibilityScene(source.duration_ms, index);
            return;
        };
        const session = self.createPlaybackScene(candidate) catch |err| {
            // An authored-scene route may be unsupported. Keep the PCM route
            // without hiding why the native scene could not be opened.
            self.last_error.store(@intFromError(err), .release);
            _ = self.openCompatibilityScene(source.duration_ms, index);
            return;
        };
        StreamWorker.acceptScene(source, candidate) catch {
            session.destroy();
            _ = self.openCompatibilityScene(source.duration_ms, index);
            return;
        };
        session.primary.duration_ms = source.duration_ms;
        session.primary.queue_index = index;
        session.primary.transition_id = self.active_transition;
        if (!self.scene_wait_for_pcm.load(.acquire)) self.current_authored_stem.store(!candidate.ordinary_pcm, .release);
        if (self.needsProgram(candidate.ordinary_pcm)) {
            self.lead_edge = session;
            return;
        }
        self.scene = session;
        self.scene_duration.store(source.duration_ms, .release);
        self.audible_scene.store(session, .release);
    }

    fn openRemoteScene(self: *Engine, stream: *StreamWorker) void {
        const candidate = pendingSceneOffer(stream) orelse {
            if (self.openCompatibilityScene(self.stream_duration, self.stream_index)) |slot|
                if (self.scene != null) slot.lane.setGain(self.remoteGain(stream));
            return;
        };
        const scene = self.createPlaybackScene(candidate) catch {
            stream.beginScene(null, self.sequence, null);
            if (self.openCompatibilityScene(self.stream_duration, self.stream_index)) |slot|
                if (self.scene != null) slot.lane.setGain(self.remoteGain(stream));
            return;
        };
        if (!self.scene_wait_for_pcm.load(.acquire)) self.current_authored_stem.store(!candidate.ordinary_pcm, .release);
        if (self.needsProgram(candidate.ordinary_pcm)) {
            self.lead_edge = scene;
            stream.beginScene(&scene.primary.queue, self.sequence, &scene.primary.lane.producer_finished);
            return;
        }
        scene.primary.lane.setGain(self.remoteGain(stream));
        scene.primary.duration_ms = self.stream_duration;
        scene.primary.queue_index = self.stream_index;
        scene.primary.transition_id = self.active_transition;
        scene.primary.lane.media_offset = @intCast(@divTrunc(@as(i128, self.remote_scene_offset) * candidate.rate, self.rate));
        self.scene = scene;
        self.scene_duration.store(self.stream_duration, .release);
        stream.beginScene(&scene.primary.queue, self.sequence, &scene.primary.lane.producer_finished);
        self.audible_scene.store(scene, .release);
    }

    // A synchronous replacement of a published slot must be serialized
    // with render. First-time prepare does not stop or restart the device.
    fn replacePreparedScene(self: *Engine) void {
        const scene = self.scene orelse return;
        if (self.device_running and scene.prepared.?.published) {
            const deadline = c.fa_monotonic_ns() +| 100 * std.time.ns_per_ms;
            scene.withdraw.store(true, .release);
            while (true) {
                const ticket = self.work_ready.ticket();
                self.adoptScenePromotion(scene);
                self.collectRejectedScene(scene);
                if (scene.prepared == null) return;
                const remaining = deadline -| c.fa_monotonic_ns();
                if (remaining == 0) break;
                self.work_ready.waitFor(ticket, remaining);
            }
        }
        // A stopped/stalled backend cannot acknowledge. The control path
        // synchronizes once with the device before reclaiming any lease.
        const was_running = self.device_running;
        if (was_running) self.stopDevice();
        self.discardPreparedScene();
        if (was_running and !self.startDevice())
            self.last_error.store(@intFromError(error.AudioDeviceUnavailable), .release);
    }

    fn withdrawSceneFollow(self: *Engine, scene: *scenes.Session) void {
        if (scene.prepared == null or !scene.prepared.?.published) {
            self.discardPreparedScene();
            return;
        }
        if (self.device != null and !self.device_running) {
            self.discardPreparedScene();
            self.discardFollow();
            return;
        }
        scene.withdraw.store(true, .release);
    }

    fn discardPreparedScene(self: *Engine) void {
        if (self.scene) |scene| {
            self.adoptScenePromotion(scene);
            self.discardFollow();
            self.remote_follow_attached = false;
            if (scene.prepared) |slot| {
                if (slot.published) scene.cancelPrepared() else {
                    scene.prepared = null;
                    slot.destroy(self.allocator);
                }
            }
        }
    }

    fn adoptScenePromotion(self: *Engine, scene: *scenes.Session) void {
        if (scene.promoted.load(.acquire) == null) return;
        if (self.stream_worker) |previous| previous.deinit();
        self.stream_worker = null;
        if (scene.collect()) {
            self.stream_worker = self.follow_stream;
            self.follow_stream = null;
            self.stream_ready = self.stream_worker != null;
            if (self.stream_worker) |next| {
                self.stream_index = 0;
                self.remote_scene_offset = 0;
                self.stream_duration = scene.primary.duration_ms;
                self.allocator.free(self.previous_metadata);
                self.previous_metadata = self.metadata;
                self.metadata = self.takeStreamMetadata(next);
            }
            self.remote_follow_attached = false;
            self.legacy_scene_primary = self.legacy_scene_follow;
            self.legacy_scene_follow = null;
            if (self.current) |*current| current.deinit();
            self.current = self.follow;
            self.current_gain = self.follow_gain;
            self.follow = null;
            self.sequence +%= 1;
            self.commitProgramSuccessor();
            self.active_transition = self.follow_transition;
            self.markIosSuccessorCommitted(scene.primary.transition_id);
            self.follow_transition = 0;
            if (self.follow_index) |index| self.queue.commit(index, self.mode);
            self.follow_index = null;
            self.scene_duration.store(scene.primary.duration_ms, .release);
            if (self.current) |*current| {
                if (@import("metadata.zig").wire(self.allocator, current) catch null) |metadata| {
                    self.allocator.free(self.previous_metadata);
                    self.previous_metadata = self.metadata;
                    self.metadata = metadata;
                }
            }
        }
    }

    fn collectRejectedScene(self: *Engine, scene: *scenes.Session) void {
        if (scene.rejected.swap(null, .acq_rel)) |rejected| {
            const attempted = self.follow_index;
            const was_withdrawn = scene.withdrawal_completed.swap(false, .acq_rel);
            self.discardFollow();
            if (!was_withdrawn) self.follow_index = attempted;
            std.debug.assert(scene.prepared == rejected);
            scene.prepared = null;
            rejected.destroy(self.allocator);
            self.remote_follow_attached = false;
        }
    }

    fn compatibilityIntent(layout: graph.Layout, have_bank: bool) scenes.HeadphoneIntent {
        // Dry stereo keeps the existing opt-in headphone virtualization. An
        // installed/prewarmed bank only makes it available; renderScene
        // still requires the verified software-headphone route to select it.
        return if (have_bank and layout.eql(&@as(graph.Layout, .stereo))) .world_locked else .direct_stereo;
    }

    fn prepareCompatibilitySlot(self: *Engine, scene: *scenes.Session, fade: u64) !*scenes.Slot {
        // This PCM already occupies the program layout. Only genuinely dry
        // stereo can take the existing opt-in software-headphone route.
        const layout = self.programLayout();
        const slot = try scene.prepare(.{ .pcm = layout }, self.rate, self.sequence +% 1, 0, @intCast(fade), compatibilityIntent(layout, scene.config.bank != null), .{ .frames = 4 * graph.block_frames });
        slot.ordinary_program = true;
        return slot;
    }

    fn freeUnpublishedSlot(self: *Engine, scene: *scenes.Session, slot: *scenes.Slot) void {
        std.debug.assert(!slot.published);
        scene.prepared = null;
        self.legacy_scene_follow = null;
        slot.destroy(self.allocator);
    }

    fn pumpScene(self: *Engine) !bool {
        const scene = self.scene.?;
        // The old source and its graph remain alive until render acknowledges
        // the exact handoff sample and will never touch the retired slot again.
        self.adoptScenePromotion(scene);
        if (self.scene_drained.load(.acquire)) {
            // The callback removed the scene from the render slot and will
            // never touch it again. Compatibility PCM re-enters the original
            // graph (EQ, stem/time alignment, silence handling and AutoMix).
            self.retireDrainedScene();
            return false;
        }
        self.collectRejectedScene(scene);
        if (scene.withdraw.load(.acquire)) return true;
        var did_work = false;
        if (self.current) |*current| {
            if (!scene.primary.lane.producer_finished.load(.acquire) and scene.primary.queue.canPush()) {
                if (self.legacy_scene_primary) |*legacy| {
                    did_work = try legacy.feed(scene.primary, current, null);
                    self.decoded_frames = legacy.next_frame;
                } else if (try current.readBlock()) |data| {
                    try scene.primary.queue.tryPushTagged(self.sequence, data);
                    self.decoded_frames = @intCast(@as(u128, data.first_media_frame + data.frames) * self.rate / data.sample_rate);
                    did_work = true;
                } else scene.primary.lane.producer_finished.store(true, .release);
            }
        } else if (self.stream_worker) |remote| {
            if (self.legacy_scene_primary) |*legacy|
                did_work = try legacy.feed(scene.primary, null, remote);
            if (remote.failed.load(.acquire)) {
                self.source_failed.store(true, .release);
                self.last_error.store(@intFromError(error.StreamDecodeFailed), .release);
            }
            if (self.graph_clock.read()) |point| {
                if (point.generation == self.sequence) self.decoded_frames = point.media_time_us * self.rate / 1000000;
            }
        }
        // Two independent decoded scene lanes share the device rate; the fade
        // is formed only after each is spatially rendered. Unsupported source
        // layouts do not masquerade as an authored scene.
        const duration = self.scene_duration.load(.acquire);
        const lead_end = if (duration != 0) duration * self.rate / 1000 else if (scene.primary.lane.producer_finished.load(.acquire)) self.decoded_frames else std.math.maxInt(u64);
        const fade = if (duration != 0) @min(@as(u64, self.crossfade_ms) * self.rate / 1000, lead_end / 2) else 0;
        if (scene.prepared == null and self.follow_stream == null and self.follow == null and self.follow_index == null and
            self.decoded_frames >= lead_end -| fade -| 8192)
        {
            if (try self.queue.peek(self.mode)) |index| {
                // Latch this attempt until queue/source changes, avoiding
                // repeated synchronous decoder opens after a failed probe.
                self.follow_index = index;
                if (self.open(self.queue.entries.items[index]) catch null) |next| {
                    var candidate = next;
                    var retained = false;
                    defer if (!retained) candidate.deinit();
                    const typed = self.prepareNativeScene(&candidate);
                    const fade_media = lead_end - fade;
                    var typed_slot: ?*scenes.Slot = null;
                    if (typed) |format| {
                        typed_slot = scene.prepare(format.format, format.rate, self.sequence +% 1, 0, @intCast(fade), format.intent, format.sizing) catch null;
                        if (typed_slot) |slot| {
                            slot.ordinary_program = format.ordinary_pcm;
                            StreamWorker.acceptScene(&candidate, format) catch |err| {
                                self.last_error.store(@intFromError(err), .release);
                                self.freeUnpublishedSlot(scene, slot);
                                typed_slot = null;
                            };
                        }
                    }
                    const slot = typed_slot orelse self.prepareCompatibilitySlot(scene, fade) catch {
                        // Keep the previous drain path as a last resort if
                        // even the compatibility slot cannot be allocated.
                        const first = candidate.read() catch |err| failed: {
                            self.last_error.store(@intFromError(err), .release);
                            break :failed &.{};
                        };
                        if (first.len == 0) return false;
                        self.prepareFollow(index, candidate);
                        self.follow_pcm = first;
                        retained = true;
                        self.armSceneExit(fade != 0);
                        return false;
                    };
                    slot.fade_media_frame = fade_media;
                    var legacy: CompatibilityCursor = .{};
                    const ready: anyerror!bool = if (typed_slot == null)
                        legacy.feed(slot, &candidate, null)
                    else ready: {
                        if (candidate.readBlock() catch |err| break :ready err) |block| {
                            slot.queue.tryPushTagged(self.sequence +% 1, block) catch |err| break :ready err;
                            break :ready true;
                        }
                        break :ready false;
                    };
                    if (ready catch |err| failed: {
                        self.last_error.store(@intFromError(err), .release);
                        break :failed false;
                    }) {
                        self.follow = candidate;
                        self.beginProgramSuccessor();
                        if (typed_slot == null) self.legacy_scene_follow = legacy;
                        retained = true;
                        self.follow_transition = self.queue.entries.items[index].transition_id;
                        self.follow_gain = self.entryGain(self.queue.entries.items[index], &self.follow.?);
                        slot.lane.setGain(self.follow_gain);
                        slot.duration_ms = candidate.duration_ms;
                        slot.queue_index = @intCast(index);
                        slot.transition_id = self.follow_transition;
                        scene.publish();
                        did_work = true;
                    } else self.freeUnpublishedSlot(scene, slot);
                }
            }
        }
        if (self.follow_stream) |next| {
            if (next.rate.load(.acquire) == self.rate and !self.remote_follow_attached) {
                const offered = pendingSceneOffer(next);
                const fade_media = lead_end -| fade;
                const typed_slot = if (offered) |candidate|
                    scene.prepare(candidate.format, candidate.rate, self.sequence +% 1, 0, @intCast(fade), candidate.intent, candidate.sizing) catch null
                else
                    null;
                const slot = typed_slot orelse self.prepareCompatibilitySlot(scene, fade) catch {
                    next.beginScene(null, self.sequence +% 1, null);
                    if (next.pcm.available() != 0) {
                        self.remote_follow_attached = true;
                        self.armSceneExit(fade != 0);
                    } else if (next.done.load(.acquire)) {
                        const failed = next.failed.load(.acquire);
                        self.discardFollow();
                        if (failed) self.last_error.store(@intFromError(error.StreamDecodeFailed), .release);
                    }
                    return true;
                };
                self.remote_follow_attached = true;
                slot.fade_media_frame = fade_media;
                slot.lane.setGain(self.remoteGain(next));
                slot.duration_ms = if (self.follow_stream_duration != 0) self.follow_stream_duration else next.duration_ms;
                slot.queue_index = 0;
                slot.transition_id = self.follow_transition;
                if (typed_slot != null) {
                    slot.ordinary_program = offered.?.ordinary_pcm;
                    next.beginScene(&slot.queue, self.sequence +% 1, &slot.lane.producer_finished);
                } else {
                    self.legacy_scene_follow = .{};
                    next.beginScene(null, self.sequence +% 1, null);
                }
            }
            if (scene.prepared) |slot| {
                if (self.legacy_scene_follow) |*legacy|
                    did_work = (try legacy.feed(slot, null, next)) or did_work;
            }
            if (scene.prepared) |slot| {
                if (!slot.published) {
                    if (slot.queue.available() != 0) {
                        scene.publish();
                        did_work = true;
                    } else if (next.done.load(.acquire)) {
                        const failed = next.failed.load(.acquire);
                        self.discardPreparedScene();
                        if (failed) self.last_error.store(@intFromError(error.StreamDecodeFailed), .release);
                    }
                }
            } else if (!self.scene_exit_to_pcm.load(.acquire) and next.done.load(.acquire)) {
                const failed = next.failed.load(.acquire);
                self.discardFollow();
                if (failed) self.last_error.store(@intFromError(error.StreamDecodeFailed), .release);
            }
        }
        if (scene.prepared) |slot| {
            if (slot.queue.canPush() and !slot.lane.producer_finished.load(.acquire) and self.follow != null) {
                if (self.legacy_scene_follow) |*legacy| {
                    const fed = legacy.feed(slot, &self.follow.?, null) catch |err| {
                        self.last_error.store(@intFromError(err), .release);
                        slot.lane.producer_finished.store(true, .release);
                        return false;
                    };
                    return !(did_work or fed);
                }
                const block = self.follow.?.readBlock() catch |err| {
                    self.last_error.store(@intFromError(err), .release);
                    slot.lane.producer_finished.store(true, .release);
                    return false;
                };
                if (block) |data| {
                    slot.queue.tryPushTagged(self.sequence + 1, data) catch |err| {
                        self.last_error.store(@intFromError(err), .release);
                        slot.lane.producer_finished.store(true, .release);
                        return false;
                    };
                    did_work = true;
                } else slot.lane.producer_finished.store(true, .release);
            }
        }
        return !did_work;
    }

    fn armSceneExit(self: *Engine, requested_fade: bool) void {
        if (requested_fade) self.mix_fallback.store(.incompatible_pipeline, .monotonic);
        self.scene_exit_to_pcm.store(true, .release);
    }

    fn retireDrainedScene(self: *Engine) void {
        if (self.stream_worker) |stream| stream.deinit();
        self.stream_worker = null;
        self.closeScene();
        self.remote_follow_attached = false;
        if (!self.promoteFollowStream()) {
            if (self.follow != null) self.promote() else self.finished.store(true, .release);
        }
        self.resetSilence() catch |err| {
            self.last_error.store(@intFromError(err), .release);
        };
    }

    const WideRaw = enum { stereo, unverified, waiting, end };
    const WideSample = union(enum) { pcm: bool, waiting, end };
    const WidePitchLane = struct {
        cursor: @import("nodes/time_stretch.zig").Cursor = .{},
        active: bool = false,
        // End of verified input, not necessarily EOF. The first unverified
        // full-width frame remains in the raw buffer for dry playback.
        limit: ?u64 = null,
        wet: f32 = 0,
        last_ratio: f32 = 1,
        raw_end: bool = false,
        remote_stereo_samples: usize = 0,

        fn reset(self: *WidePitchLane) void {
            self.active = false;
            self.limit = null;
            self.wet = 0;
            self.last_ratio = 1;
            self.raw_end = false;
            self.remote_stereo_samples = 0;
        }

        fn hasLookahead(self: *const WidePitchLane) bool {
            return self.active and self.cursor.position() < (self.limit orelse self.cursor.written);
        }
    };

    const WideReader = struct {
        engine: *Engine,
        program: *const wide_playback.Program,
        lane: *WidePitchLane,
        follow: bool,
        stream: ?*StreamWorker,
        fronts: [2]usize,

        pub fn readIncoming(self: *WideReader) !?graph.Stereo {
            const lane = self.lane;
            if (lane.limit == null) {
                switch (try self.engine.loadWidePcm(self.program.channels, self.follow, self.stream)) {
                    .waiting => return null,
                    .unverified, .end => lane.limit = lane.cursor.written,
                    .stereo => {
                        const frame = self.engine.takeWidePcm(self.program.channels, self.follow);
                        return .{ frame[self.fronts[0]], frame[self.fronts[1]] };
                    },
                }
            }
            // Matches stereo's bounded interpolation tail. Never pad a
            // temporary network wait or read across an unverified boundary.
            return if (lane.cursor.written - lane.limit.? < 4096) .{ 0, 0 } else null;
        }
    };

    fn loadWidePcm(self: *Engine, channels: usize, follow: bool, stream: ?*StreamWorker) !WideRaw {
        const lane = if (follow) &self.wide_follow_pitch else &self.wide_lead_pitch;
        const pcm = if (follow) &self.follow_pcm else &self.pcm;
        const offset = if (follow) &self.follow_offset else &self.pcm_offset;
        if (lane.raw_end) return .end;
        if (offset.* + channels > pcm.*.len) {
            offset.* = 0;
            if (stream) |source| {
                const buffer: []f32 = if (follow) &self.wide_follow_buffer else &self.stream_buffer;
                const read_start = source.pcm.read.load(.monotonic);
                const count = try self.takeRemoteEdge(source, @intFromBool(follow), buffer);
                pcm.* = buffer[0..count];
                if (count == 0) {
                    if (!source.done.load(.acquire) or source.pcm.available() >= channels) return .waiting;
                    lane.raw_end = true;
                    return .end;
                }
                const proven_end = source.verified_stereo_prefix.load(.acquire);
                // The prefix is credited by the producer before its write
                // release. A newer marker may include more data, not less.
                lane.remote_stereo_samples = @min(count, proven_end -| read_start);
            } else {
                const selected = if (follow) &self.follow else &self.current;
                pcm.* = if (selected.*) |*input| try self.readLocal(input, @intFromBool(follow)) else &.{};
                if (pcm.*.len < channels) {
                    lane.raw_end = true;
                    return .end;
                }
            }
        }
        if (if (follow) self.next_edge else self.lead_edge) |edge|
            return if (self.compatibilityCursor(@intFromBool(follow)).* == null and self.provenSceneStereoFronts(edge.primary)) .stereo else .unverified;
        if (stream != null) return if (offset.* + channels <= lane.remote_stereo_samples) .stereo else .unverified;
        const selected = if (follow) &self.follow else &self.current;
        return if (selected.*.?.directWideStereo()) .stereo else .unverified;
    }

    fn takeWidePcm(self: *Engine, channels: usize, follow: bool) []const f32 {
        const pcm = if (follow) self.follow_pcm else self.pcm;
        const offset = if (follow) &self.follow_offset else &self.pcm_offset;
        const frame = pcm[offset.*..][0..channels];
        offset.* += channels;
        return frame;
    }

    fn nextWidePcm(self: *Engine, program: *const wide_playback.Program, follow: bool, stream: ?*StreamWorker, output: []f32) anyerror!WideSample {
        const lane = if (follow) &self.wide_follow_pitch else &self.wide_lead_pitch;
        const position = if (follow) self.follow_frames else self.decoded_frames;
        const ratio = if (@import("builtin").os.tag == .windows and self.rate == DefaultRate and
            program.stereo_fronts != null) self.singPitch() else 1;
        if (lane.active) {
            if (lane.limit) |end| {
                if (position >= end) {
                    lane.active = false;
                    lane.limit = null;
                    lane.wet = 0;
                }
            }
        }
        if (!lane.active) {
            const raw = try self.loadWidePcm(program.channels, follow, stream);
            switch (raw) {
                .end => return .end,
                .waiting => return .waiting,
                else => {},
            }
            if (ratio == 1 or raw != .stereo) {
                @memcpy(output, self.takeWidePcm(program.channels, follow));
                return .{ .pcm = raw == .stereo };
            }
            lane.cursor.resetAt(position);
            lane.active = true;
            lane.last_ratio = ratio;
        }
        const fronts = program.stereo_fronts.?;
        var reader: WideReader = .{ .engine = self, .program = program, .lane = lane, .follow = follow, .stream = stream, .fronts = fronts };
        const dry = (try lane.cursor.peekNominal(&reader)) orelse return .waiting;
        if (lane.limit) |end| {
            if (position >= end) {
                lane.active = false;
                lane.limit = null;
                lane.wet = 0;
                return self.nextWidePcm(program, follow, stream, output);
            }
        }
        const ramp: f32 = 128;
        if (ratio != 1) lane.last_ratio = ratio;
        const want_wet = ratio != 1 or lane.wet > 1 / ramp;
        if (!want_wet) lane.cursor.clearPitchGrains();
        const wet = (try lane.cursor.next(&reader, self.transitionHop(), 1, if (want_wet) lane.last_ratio else 1)) orelse return .waiting;
        lane.wet = if (ratio != 1) @min(1, lane.wet + 1 / ramp) else @max(0, lane.wet - 1 / ramp);
        const coverage = if (lane.limit) |end| @min(lane.wet, @as(f32, @floatFromInt(end -| position -| 1)) / ramp) else lane.wet;
        // The verified conversion places this source in named fronts only.
        // No resampling/mapping or time change touches other layouts.
        @memset(output, 0);
        for (fronts, dry, wet) |ch, a, b| output[ch] = a + (b - a) * coverage;
        if (ratio == 1 and lane.wet == 0 and lane.cursor.position() == lane.cursor.written and lane.limit == null)
            lane.active = false;
        return .{ .pcm = true };
    }

    fn pumpWide(self: *Engine) !bool {
        const program = self.wide.?;
        const channels = program.channels;
        const capacity = 128;
        var records: [capacity]Frame = undefined;
        var pcm: [capacity]wide_playback.Frame = undefined;
        var produced: usize = 0;
        var waiting = false;
        while (produced < capacity) {
            if (self.handoff_ready) {
                if (produced != 0) break;
                if (self.generation.load(.acquire) != self.sequence) return true;
                if (self.promoteFollowStream()) return false;
                if (self.stream_worker) |remote| {
                    if (try self.finishRemoteTransition(remote)) return false;
                } else if (self.follow != null) {
                    self.promote();
                    return false;
                }
                self.handoff_ready = false;
            }
            const stream = self.stream_worker;
            if (stream) |remote| {
                if (!try self.ensureStreamReady(remote)) {
                    waiting = true;
                    break;
                }
                if (self.scene != null) break;
            }
            const remote_gain = if (stream) |remote|
                (if (remote.remote == null) self.stream_gain else self.remoteGain(remote))
            else
                self.current_gain;
            if (stream == null and self.current == null) break;
            const gain = if (self.gain_enabled) remote_gain else 1;
            const duration = if (stream != null) self.stream_duration else self.current.?.duration_ms;
            pcm[produced] = @splat(0);
            const lead = try self.nextWidePcm(program, false, stream, pcm[produced][0..channels]);
            switch (lead) {
                .pcm => {},
                .waiting => {
                    waiting = true;
                    break;
                },
                .end => {
                    if (stream) |remote| {
                        waiting = try self.endStream(remote);
                        break;
                    }
                    switch (try self.advanceLocalTrack(produced)) {
                        .advanced => if (self.scene == null) continue else break,
                        .end_turn => break,
                        .await_presentation => {
                            waiting = true;
                            break;
                        },
                    }
                },
            }
            for (pcm[produced][0..channels]) |*sample| sample.* *= gain;
            const mix = try self.readWideTransition(program, duration * self.rate / 1000, pcm[produced][channels..][0..channels]);
            const lead_stereo = lead.pcm;
            const follow_stereo = mix.stereo;
            if (self.wide_voice_generation != self.sequence) {
                self.wide_voice_next_frame += 1;
                self.wide_voice_generation = self.sequence;
            }
            self.decoded_frames += 1;
            records[produced] = .{
                .pcm = .{ 0, 0 },
                .adapted = self.adaptedSignal(.{ .mix = mix.progress }),
                .transition = .{
                    .mix = mix.progress,
                    .soundstage = self.soundstage,
                    .stems = self.render_incoming_separator != null and self.wantsNeutral(0) and self.automation != null,
                    .voice_mix = @max(0, mix.progress),
                    .bed_mix = @max(0, mix.progress),
                    .overlap = self.overlapSample(mix.progress, self.follow_frames, 1),
                },
                .wide_voice_frame = self.wide_voice_next_frame,
                .wide_voice_mask = @as(u2, @intFromBool(lead_stereo)) | (@as(u2, @intFromBool(follow_stereo)) << 1),
                .media_us = self.decoded_frames * 1000000 / self.rate,
                .duration = duration,
                .generation = self.sequence,
                .index = if (stream != null) self.stream_index else if (self.queue.selected) |index| @intCast(index) else -1,
                .transition_id = self.active_transition,
                .lead_identity = self.program_lead_id,
                .incoming_identity = self.program_successors.preparing,
            };
            self.wide_voice_next_frame += 1;
            produced += 1;
        }
        // Publish PCM before the metadata commit. Render acquires the latter,
        // then reads both rings with a single bounded batch each.
        if (program.pcm.push(pcm[0..produced]) != produced) unreachable;
        if (self.output.push(records[0..produced]) != produced) unreachable;
        return waiting;
    }

    const WideTransition = struct { progress: f32 = -1, stereo: bool = false };
    fn readWideTransition(self: *Engine, program: *const wide_playback.Program, end_frame: u64, incoming: []f32) !WideTransition {
        const fade = @min(@as(u64, self.crossfade_ms) * self.rate / 1000, end_frame / 2);
        if (fade == 0 or !self.prepareTransition(end_frame, fade)) return .{};
        const frame = self.decoded_frames;
        if (self.automation) |plan| {
            // Preserve authored speaker geometry. Consume the scheduled
            // pickup in the common device clock, without stereo time stretch.
            var budget: usize = 4096;
            while (self.follow_frames < plan.incoming_offset and budget != 0) : (budget -= 1) {
                const skipped = try self.nextWidePcm(program, true, self.follow_stream, incoming);
                if (skipped != .pcm) return .{};
                self.follow_frames += 1;
            }
            if (self.follow_frames < plan.incoming_offset or frame < plan.start) return .{};
        } else if (frame < end_frame -| fade) return .{};
        const sample = self.nextWidePcm(program, true, self.follow_stream, incoming) catch {
            self.discardFollow();
            return .{};
        };
        if (sample != .pcm) return .{};
        self.follow_frames += 1;
        const gain = self.transitionGain();
        for (incoming) |*value| value.* *= gain;
        if (self.automation) |*plan| {
            if (self.mix_started_at == null) {
                if (plan.recoverLate(frame, end_frame, self.rate)) self.mix_fallback.store(.late_source, .monotonic);
                self.mix_started_at = frame;
                self.executed_span_ms.store(@intCast((plan.end -| frame) * 1000 / self.rate), .monotonic);
            }
            const mix_start = self.mix_started_at.?;
            const span = @max(1, plan.end -| mix_start);
            const t = @as(f32, @floatFromInt(@min(frame - mix_start, span))) / @as(f32, @floatFromInt(span));
            self.handoff_ready = plan.early and frame >= plan.end;
            return .{ .progress = t, .stereo = sample.pcm };
        }
        const progress = @as(f32, @floatFromInt(self.decoded_frames - (end_frame - fade))) / @as(f32, @floatFromInt(fade));
        return .{ .progress = @min(1, progress), .stereo = sample.pcm };
    }

    fn pump(self: *Engine) !bool {
        var records: [512]Frame = undefined;
        var count: usize = 0;
        var decode_blocks: usize = 0;
        var needs_event = false;
        while (count < records.len and self.current != null) {
            if (self.handoff_ready) {
                switch (try self.advanceLocalTrack(count)) {
                    .advanced => if (self.scene != null) break,
                    .end_turn => break,
                    .await_presentation => {
                        needs_event = true;
                        break;
                    },
                }
                continue;
            }
            if (!self.lead_stretch and self.pcm_offset >= self.pcm.len) {
                if (decode_blocks == 4) break;
                decode_blocks += 1;
                const staged_gap = try self.silenceBoundary();
                if (!staged_gap) {
                    if (self.resume_pcm.len == 0) {
                        self.pcm = try self.readLocal(&self.current.?, 0);
                    } else {
                        self.pcm = self.resume_pcm;
                        self.resume_pcm = &.{};
                    }
                    self.pcm_offset = 0;
                }
                if (self.pcm.len == 0) {
                    switch (try self.advanceLocalTrack(count)) {
                        .advanced => if (self.scene != null) break,
                        .end_turn => break,
                        .await_presentation => {
                            needs_event = true;
                            break;
                        },
                    }
                    continue;
                }
                if (!staged_gap) try self.filterLeadBlock();
                if (self.pcm.len == 0) continue;
            }
            const sample = (try self.nextLead(null)) orelse {
                switch (try self.advanceLocalTrack(count)) {
                    .advanced => if (self.scene != null) break,
                    .end_turn => break,
                    .await_presentation => {
                        needs_event = true;
                        break;
                    },
                }
                continue;
            };
            const end_frame = self.current.?.duration_ms * self.rate / 1000;
            const transition = try self.readTransition(end_frame);
            const pcm: graph.Stereo = .{ sample[0] * self.current_gain, sample[1] * self.current_gain };
            self.advanceLead();
            records[count] = .{ .pcm = pcm, .transition = transition, .adapted = self.adaptedSignal(transition), .media_us = self.decoded_frames * 1000000 / self.rate, .duration = self.current.?.duration_ms, .generation = self.sequence, .index = if (self.queue.selected) |index| @intCast(index) else -1, .transition_id = self.active_transition, .lead_identity = self.program_lead_id, .incoming_identity = self.program_successors.preparing };
            count += 1;
        }
        _ = self.output.push(records[0..count]);
        return needs_event;
    }
    const Advance = enum { advanced, end_turn, await_presentation };
    fn advanceLocalTrack(self: *Engine, buffered: usize) !Advance {
        // Keep at most the audible track and its successor alive.
        if (self.generation.load(.acquire) != self.sequence) return .await_presentation;
        if (self.follow_stream != null and buffered != 0) return .end_turn;
        if (self.promoteFollowStream()) return .end_turn;
        if (self.follow == null) {
            const next = (try self.queue.peek(self.mode)) orelse {
                self.finished.store(true, .release);
                return .end_turn;
            };
            self.prepareFollow(next, try self.open(self.queue.entries.items[next]));
        }
        self.promote();
        return .advanced;
    }
    const LeadReader = struct {
        engine: *Engine,
        stream: ?*@import("nodes/stream_decoder.zig").Worker,
        pub fn readIncoming(self: *LeadReader) !?graph.Stereo {
            const e = self.engine;
            const sample = try e.readLeadRaw(self.stream) orelse return null;
            if (e.lead_eof == null) {
                e.lead_positions[@intCast(e.lead_cursor.written % e.lead_positions.len)] = e.lead_read_frame;
            }
            return sample;
        }
    };
    pub fn setSingPitch(self: *Engine, semitones: i32) bool {
        if (self.wide_active.load(.acquire) and semitones != 0 and
            (!(@import("builtin").os.tag == .windows) or !self.wide_pitch_source_eligible.load(.acquire))) return false;
        if (semitones < -6 or semitones > 6) return false;
        const ratio = @exp2(@as(f32, @floatFromInt(semitones)) / 12);
        self.sing_ratio.store(@bitCast(ratio), .release);
        self.work_ready.notify();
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
        self.lead_read_frame = if (self.pcm_filtered)
            self.silence_base +| self.silence.?.positions.items[offset / 2]
        else
            self.lead_read_frame +| 1;
        return .{ self.pcm[offset], self.pcm[offset + 1] };
    }
    fn readLeadRaw(self: *Engine, stream: ?*@import("nodes/stream_decoder.zig").Worker) !?graph.Stereo {
        if (self.takeLeadSample()) |sample| return sample;
        while (self.lead_eof == null) {
            if (try self.silenceBoundary()) return self.takeLeadSample();
            if (stream) |worker_stream| {
                const count = try self.takeRemoteLead(worker_stream, &self.stream_buffer);
                if (count == 0 and !worker_stream.done.load(.acquire)) return null;
                if (count == 0 and worker_stream.failed.load(.acquire)) return error.StreamDecodeFailed;
                self.pcm = self.stream_buffer[0..count];
            } else if (self.resume_pcm.len != 0) {
                self.pcm = self.resume_pcm;
                self.resume_pcm = &.{};
            } else {
                self.pcm = try self.readLocal(&self.current.?, 0);
            }
            self.pcm_offset = 0;
            if (self.pcm.len > 0) {
                try self.filterLeadBlock();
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
        if (!self.lead_stretch) {
            self.decoded_frames = self.lead_read_frame;
            return;
        }
        const written = self.lead_cursor.written;
        const end = @min(self.lead_cursor.position(), written, self.lead_eof orelse written);
        const first = @max(self.lead_cursor.cache_floor, written -| self.lead_positions.len);
        if (end > first) {
            const mapped = self.lead_positions[@intCast((end - 1) % self.lead_positions.len)];
            self.decoded_frames = @max(self.decoded_frames, mapped);
        }
    }
    fn transitionHop(self: *const Engine) usize {
        return std.math.clamp(self.rate / 100, 64, 1024);
    }
    fn prepareTransition(self: *Engine, end_frame: u64, fade: u64) bool {
        return self.prepareTransitionEdges(end_frame, fade) catch |err| {
            // A corrupt or unavailable successor must never stop the lead.
            const attempted = self.follow_index;
            self.discardFollow();
            self.follow_index = attempted;
            self.last_error.store(@intFromError(err), .release);
            self.mix_fallback.store(.late_source, .monotonic);
            return false;
        };
    }

    fn prepareTransitionEdges(self: *Engine, end_frame: u64, fade: u64) !bool {
        const frame = self.decoded_frames;
        const early = if (self.soundstage) @as(u64, self.rate) * 2 else 0;
        if (self.automation == null) {
            const horizon = if (self.soundstage and self.mix_hints != null)
                @max(fade, @as(u64, self.rate) * if (self.mix_hints.?[8] > 0) automix.Schedule.max_handoff_seconds else automix.Schedule.max_fade_seconds)
            else
                fade;
            if (frame < end_frame -| horizon -| early) return false;
        }

        if (self.follow_stream == null and self.follow == null and self.follow_index == null) {
            if (try self.queue.peek(self.mode)) |index| {
                if (self.open(self.queue.entries.items[index]) catch null) |following| {
                    self.prepareFollow(index, following);
                } else self.follow_index = index;
            }
        }
        if (self.follow_stream == null and self.follow == null) return false;
        if (self.local_scene_candidate) |candidate| {
            self.local_scene_candidate = null;
            if (self.createPlaybackScene(candidate)) |edge| {
                if (StreamWorker.acceptScene(&self.follow.?, candidate)) {
                    self.next_edge = edge;
                } else |err| {
                    edge.destroy();
                    self.last_error.store(@intFromError(err), .release);
                }
            } else |err| self.last_error.store(@intFromError(err), .release);
        }
        if (self.follow_stream) |stream| {
            if (stream.rate.load(.acquire) != self.rate) return false;
            if (self.next_edge == null) if (pendingSceneOffer(stream)) |candidate| {
                if (self.createPlaybackScene(candidate)) |edge| {
                    self.next_edge = edge;
                    edge.primary.lane.setGeneration(self.sequence +% 1);
                    stream.beginScene(&edge.primary.queue, self.sequence +% 1, &edge.primary.lane.producer_finished);
                } else |err| {
                    self.last_error.store(@intFromError(err), .release);
                    stream.beginScene(null, self.sequence +% 1, null);
                }
            };
        }
        if (self.next_edge == null and !self.compatibility_next_unavailable) {
            if (self.createCompatibilityEdge()) |edge| {
                edge.primary.lane.setGeneration(self.sequence +% 1);
                self.next_edge = edge;
                self.legacy_next_edge = .{};
            } else |err| {
                self.compatibility_next_unavailable = true;
                self.last_error.store(@intFromError(err), .release);
            }
        }
        if (self.follow_stream) |stream| if (self.next_edge) |edge| {
            if (self.legacy_next_edge == null) try self.fillEdge(edge, stream, 1);
        };

        if (self.soundstage and self.automation == null and self.follow_frames == 0) {
            var outgoing = if (self.current) |*local| automix.Track.read(local) else if (self.stream_worker) |stream| stream.track else automix.Track{};
            var incoming = if (self.follow) |*local| automix.Track.read(local) else self.follow_stream.?.track;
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
            const missing = self.render_separator == null or self.render_incoming_separator == null or
                !self.ordinaryProgramLane(0) or !self.ordinaryProgramLane(1);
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
        return true;
    }

    fn readTransition(self: *Engine, end_frame: u64) !Transition {
        const fade = @min(@as(u64, self.crossfade_ms) * self.rate / 1000, end_frame / 2);
        if (self.silence != null or fade == 0 or end_frame == 0) return .{};
        if (!self.prepareTransition(end_frame, fade)) return .{};
        const frame = self.decoded_frames;
        if (self.automation) |*plan| {
            const selected_style = if (self.mix_hints) |hints| automix.MixStyle.read(hints[9]) else .blend;
            const paired = self.render_separator != null and self.render_incoming_separator != null;
            const stems_requested = paired and (self.ordinaryProgramLane(0) or self.ordinaryProgramLane(1)) and
                self.mix_hints != null and plan.end - plan.start > self.rate and !selected_style.usesOriginalPcm();
            const warmup = frame + self.rate / 2 >= plan.start;
            if (!self.follow_cursor.prime(self) or frame < plan.start) return .{ .stems = stems_requested and warmup };
            if (self.mix_started_at == null) {
                if (end_frame -| frame < self.rate / 40) return .{};
                if (!plan.early and plan.end -| frame < self.rate / 40) return .{};
                if (self.follow_stream) |stream| {
                    // Leave room for a producer block. Waiting for a completely
                    // full ring can stall a producer that writes whole blocks.
                    const reserve = @as(u64, self.rate) * 3 / 4;
                    const buffered_frames = @min(stream.pcm.data.len / 2 * 3 / 4, reserve, if (plan.early) (plan.end -| frame) + self.rate / 8 else plan.end -| frame);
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
                    .style = @backingInt(style) * automix.MixStyle.stride,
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
                .overlap = self.overlapSample(
                    progress,
                    self.follow_cursor.position(),
                    if (self.mix_hints != null) 2 else 1,
                ),
                .soundstage = self.soundstage,
                .stems = stems,
                .timing = timing,
                .voice_mix = voice * self.mix_availability,
                .bed_mix = transitionBed(window, plan.end - mix_start, self.rate, progress * self.mix_availability),
                .style = @backingInt(style) * automix.MixStyle.stride,
                .drum_loop_ms = loop_ms,
            };
        }
        if (frame < end_frame - fade) return .{};
        const sample = try self.follow_cursor.next(self, self.transitionHop(), 1, self.singPitch()) orelse return .{};
        const gain = self.transitionGain();
        const t = @as(f32, @floatFromInt(@min(self.follow_frames, fade))) / @as(f32, @floatFromInt(fade));
        self.follow_frames += 1;
        return .{ .incoming = .{ sample[0] * gain, sample[1] * gain }, .mix = t, .soundstage = self.soundstage, .overlap = self.overlapSample(t, self.follow_cursor.position(), 1) };
    }
    fn overlapSample(self: *const Engine, progress: f32, incoming_frame: u64, mode: u32) Overlap {
        if (self.follow_transition == 0 or progress <= 0) return .{};
        return .{
            .next_transition_id = self.follow_transition,
            .incoming_us = incoming_frame * 1000000 / self.rate,
            .progress = @min(1, progress),
            .mode = mode,
        };
    }
    pub fn readIncoming(self: *Engine) !?graph.Stereo {
        if (self.follow_stream) |stream| {
            var incoming: graph.Stereo = undefined;
            const count = self.takeRemoteEdge(stream, 1, &incoming) catch |err| {
                self.last_error.store(@intFromError(err), .release);
                self.mix_fallback.store(.late_source, .release);
                return null;
            };
            return if (count == incoming.len) incoming else null;
        }
        const follow = if (self.follow) |*decoder_input| decoder_input else return null;
        if (self.follow_offset >= self.follow_pcm.len) {
            self.follow_pcm = self.readLocal(follow, 1) catch |err| {
                self.last_error.store(@intFromError(err), .release);
                self.mix_fallback.store(.late_source, .release);
                return null;
            };
            self.follow_offset = 0;
        }
        if (self.follow_offset + 1 >= self.follow_pcm.len) return null;
        const offset = self.follow_offset;
        self.follow_offset += 2;
        return .{ self.follow_pcm[offset], self.follow_pcm[offset + 1] };
    }
    pub fn skipIncoming(self: *Engine, frames: usize) usize {
        if (self.follow_stream) |stream| {
            // Prime and normal reading must consume the same FIFO. An
            // adopted Scene may already hold the oldest PCM in its lease
            // or rendered cursor while its worker appends newer raw frames.
            var scratch: [graph.block_frames * 2]f32 = undefined;
            const limit = @min(frames, graph.block_frames * 4);
            var skipped: usize = 0;
            while (skipped < limit) {
                const wanted = @as(usize, @min(limit - skipped, graph.block_frames)) * 2;
                const count = self.takeRemoteEdge(stream, 1, scratch[0..wanted]) catch |err| {
                    self.last_error.store(@intFromError(err), .release);
                    self.mix_fallback.store(.late_source, .release);
                    break;
                };
                if (count == 0) break;
                skipped += count / 2;
            }
            if (skipped != 0) stream.space_ready.notify();
            return skipped;
        }
        const follow = if (self.follow) |*input| input else return 0;
        var skipped: usize = 0;
        while (skipped < frames) {
            if (self.follow_offset >= self.follow_pcm.len) {
                self.follow_pcm = self.readLocal(follow, 1) catch break;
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
        if (self.wide != null) return self.follow_frames;
        return @min(self.follow_cursor.handoffPosition(), self.follow_cursor.written);
    }
    fn remoteGain(self: *const Engine, stream: *const @import("nodes/stream_decoder.zig").Worker) f32 {
        if (!self.gain_enabled) return 1;
        const db = if (self.album_gain) stream.album_gain_db orelse stream.track_gain_db else stream.track_gain_db;
        return dsp.gain(db orelse 0);
    }
    fn promoteFollowStream(self: *Engine) bool {
        const next = self.follow_stream orelse return false;
        const offered = if (self.next_edge == null) pendingSceneOffer(next) else null;
        const wide_pending = self.wide != null and (self.follow_offset < self.follow_pcm.len or
            self.wide_follow_pitch.hasLookahead());
        const empty_compatibility = if (self.legacy_next_edge) |cursor|
            cursor.next_frame == 0 and next.pcm.available() == 0
        else
            false;
        if (next.rate.load(.acquire) != self.rate or empty_compatibility or (offered == null and self.next_edge == null and !wide_pending and
            next.pcm.available() == 0 and (self.follow_frames == 0 or next.done.load(.acquire))))
        {
            self.discardFollow();
            return false;
        }
        const position = self.transitionPosition();
        const id = self.follow_transition;
        const cached = if (self.wide == null) self.follow_cursor.takeLookahead(&self.promoted_pcm) else 0;
        const wide_lane = if (self.wide != null) self.wide_follow_pitch else null;
        const wide_staged = if (wide_lane != null) self.follow_pcm.len else 0;
        const wide_offset = self.follow_offset;
        if (wide_staged != 0) @memcpy(self.stream_buffer[0..wide_staged], self.follow_pcm);
        const duration = if (self.follow_stream_duration != 0) self.follow_stream_duration else next.duration_ms;
        self.follow_stream = null;
        const promoted_edge = self.next_edge;
        const promoted_compatibility = self.legacy_next_edge;
        self.next_edge = null;
        self.commitProgramSuccessor();
        self.closeDecoders();
        self.lead_edge = promoted_edge;
        self.legacy_lead_edge = promoted_compatibility;
        self.mix_hints = null;
        self.stream_worker = next;
        self.active_transition = id;
        self.markIosSuccessorCommitted(id);
        self.stream_ready = true;
        self.stream_index = 0;
        self.stream_duration = duration;
        self.remote_scene_offset = 0;
        self.decoded_frames = position;
        if (wide_lane) |lane| {
            self.wide_lead_pitch = lane;
            self.pcm = self.stream_buffer[0..wide_staged];
            self.pcm_offset = wide_offset;
        } else {
            self.pcm = self.promoted_pcm[0..cached];
            self.pcm_offset = 0;
        }
        self.sequence +%= 1;
        self.allocator.free(self.previous_metadata);
        self.previous_metadata = self.metadata;
        self.metadata = self.takeStreamMetadata(next);
        self.resetSilence() catch |err| {
            self.last_error.store(@intFromError(err), .release);
        };
        if (offered != null) {
            self.scene_wait_for_pcm.store(true, .release);
            self.openRemoteScene(next);
            if (self.scene == null) self.scene_wait_for_pcm.store(false, .release);
        } else if (self.lead_edge == null) {
            self.restoreCompatibilityEdge(self.decoded_frames + @as(u64, @intCast((self.pcm.len - self.pcm_offset) / self.programLayout().channels())));
        }
        return true;
    }
    fn prepareFollow(self: *Engine, index: usize, following: decoder.Decoder) void {
        self.follow = following;
        self.beginProgramSuccessor();
        if (self.scene == null) self.local_scene_candidate = self.prepareNativeScene(&self.follow.?);
        self.follow_index = index;
        self.follow_transition = self.queue.entries.items[index].transition_id;
        self.follow_frames = 0;
        self.follow_cursor.reset(0);
        self.follow_offset = 0;
        self.follow_pcm = &.{};
        self.follow_gain = self.entryGain(self.queue.entries.items[index], &self.follow.?);
        self.wide_follow_pitch.reset();
    }
    fn restoreCompatibilityEdge(self: *Engine, next_frame: u64) void {
        // A typed offer refused before reading can still use the original PCM
        // producer. Preserve already rendered Program lookahead ahead of
        // this cursor; only future decoder samples enter the new dry slot.
        const edge = self.createCompatibilityEdge() catch |err| {
            self.last_error.store(@intFromError(err), .release);
            return;
        };
        edge.primary.lane.setGeneration(self.sequence);
        self.lead_edge = edge;
        self.legacy_lead_edge = .{ .next_frame = next_frame };
    }

    fn promote(self: *Engine) void {
        if (self.lead_edge) |edge| edge.destroy();
        self.lead_edge = self.next_edge;
        self.legacy_lead_edge = self.legacy_next_edge;
        self.next_edge = null;
        self.legacy_next_edge = null;
        self.compatibility_next_unavailable = false;
        if (self.current) |*current| current.deinit();
        self.current = self.follow;
        self.follow = null;
        self.commitProgramSuccessor();
        self.active_transition = self.follow_transition;
        self.markIosSuccessorCommitted(self.active_transition);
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
        if (self.wide != null) std.mem.swap(WidePitchLane, &self.wide_lead_pitch, &self.wide_follow_pitch);
        self.sequence +%= 1;
        self.resetSilence() catch |err| {
            self.last_error.store(@intFromError(err), .release);
        };
        self.follow_pcm = &.{};
        self.follow_offset = 0;
        if (self.local_scene_candidate != null) {
            // Publish only after the regular decoder has submitted the tail.
            // Render consumes the old ring and its DSP lookahead before taking
            // the scene; no callback is stopped at this format boundary.
            self.local_scene_candidate = null;
            self.scene_wait_for_pcm.store(true, .release);
            self.openScene(&self.current.?, @intCast(self.queue.selected.?));
            if (self.scene != null) self.refreshGain() else self.scene_wait_for_pcm.store(false, .release);
        } else if (self.lead_edge == null) {
            const staged = self.pcm.len - self.pcm_offset + self.resume_pcm.len;
            self.restoreCompatibilityEdge(self.decoded_frames + @as(u64, @intCast(staged / self.programLayout().channels())));
        }
    }
    fn renderCallback(context: ?*anyopaque, samples: [*c]f32, frames: u32) callconv(.c) void {
        const self: *Engine = @ptrCast(@alignCast(context.?));
        self.renderDevice(samples[0 .. @as(usize, frames) * self.callback_pcm.destination_channels]);
    }

    /// Device channel order is immutable until the old native callback has
    /// stopped. The packed native-stereo path needs no output copy.
    fn renderScene(self: *Engine, scene: *scenes.Session, samples: []f32, mapping: *const output_sink.Mapper, stamp: CallbackStamp, allow_headphones: bool) usize {
        const channels = mapping.destination_channels;
        const render_time = stamp.render_ns;
        @memset(samples, 0);
        self.spectrum.clock_ms = @truncate(render_time / std.time.ns_per_ms);
        const reset = self.reset_graph.swap(false, .acq_rel);
        if (self.spectrum_reset.swap(false, .acq_rel) or reset) self.spectrum.reset();
        const paused = self.paused.resolve(render_time);
        if (paused != self.render_paused) {
            self.ramp.set(if (paused) 0 else 1, self.rate / 10);
            self.render_paused = paused;
        }
        if (scene.activatePending()) self.work_ready.notify();
        const analyzing = !paused;
        const meter_active = self.spectrum.begin(self.spectrum.clock_ms, analyzing);
        const visual_active = self.spectrum.visual.begin(self.spectrum.clock_ms, analyzing);
        const rms_active = self.measureRms(self.spectrum.clock_ms);
        if (meter_active) self.spectrum.configureRate(self.rate);
        if (paused and self.ramp.value == 0) {
            self.presented_overlap.invalidate();
            self.rms.store(0, .release);
            self.state.store(@backingInt(State.paused), .release);
            return samples.len;
        }
        const headphones = scene.useHeadphones(allow_headphones and
            self.softwareHeadphoneRouteActive() and mapping.destination.eql(&@as(graph.Layout, .stereo)));
        const scene_route: RenderRoute = if (headphones) .scene_headphones else .scene_speakers;
        self.render_route.store(scene_route, .monotonic);
        const stage = if (headphones) self.headphone_output else self.outputStage(mapping);
        const headphone_reset = headphones and self.headphone_discontinuity.swap(false, .acq_rel);
        if (reset or headphone_reset) stage.reset();
        self.scene_signal.store(sceneSignal(scene.consumer_primary.queue.limits.format), .monotonic);
        self.scene_buffered_slots.store(scene.consumer_primary.queue.available(), .monotonic);
        var pcm: [graph.block_frames * max_channels]f32 = undefined;
        var spectrum_stereo: [graph.block_frames * 2]f32 = undefined;
        var offset: usize = 0;
        var energy: f64 = 0;
        var missing = false;
        var follow_starved = false;
        var stopping = false;
        while (offset < samples.len / channels) {
            const requested = @min(graph.block_frames, samples.len / channels - offset);
            const count: usize = if (paused) @min(requested, self.ramp.remaining -| 1) else requested;
            if (count == 0) {
                // Like the Program path, the final zero-gain step cannot
                // consume a source frame. Keep clock and scene leases pinned
                // until playback resumes; the rest of this callback is zero.
                _ = self.ramp.next();
                self.presented_overlap.invalidate();
                break;
            }
            const time = stamp.poseAt(self.graph_frame);
            const out = samples[offset * channels ..][0 .. count * channels];
            const program = if (headphones) out else pcm[0 .. count * mapping.source_channels];
            const lead = scene.consumer_primary;
            const follow = scene.consumer_follow;
            const lead_guard = (if (headphones) lead.headphones.? else lead.speakers).needsPeakGuard();
            // The worker can retire a rejected slot immediately after
            // render publishes the acknowledgment, so snapshot scalars now.
            const follow_guard = if (follow) |next| (if (headphones) next.headphones.? else next.speakers).needsPeakGuard() else false;
            const next_transition_id = if (follow) |next| next.transition_id else 0;
            const transition_was_active = scene.overlapActive();
            const result = scene.renderAt(program, self.graph_frame, time, headphones) catch |err| {
                self.last_error.store(@intFromError(err), .release);
                @memset(out, 0);
                self.source_failed.store(true, .release);
                self.presented_overlap.invalidate();
                offset = samples.len / channels;
                missing = true;
                break;
            };
            var gains: [graph.block_frames]f32 = undefined;
            for (gains[0..count]) |*gain| gain.* = self.ramp.next();
            const guard_peaks = lead_guard or result.mixed or (result.promoted and follow_guard);
            stage.render(self.graph_frame, program, out, gains[0..count], guard_peaks);
            if (rms_active) for (out) |sample| {
                energy += sample * sample;
            };
            missing = missing or result.missing;
            follow_starved = follow_starved or result.follow_starved;
            if (!paused and result.overlap != null) {
                const blend = result.overlap.?;
                self.presented_overlap.publish(.{
                    .outgoing_us = @intCast(@as(u128, blend.outgoing.frame) * 1000000 / blend.outgoing.sample_rate),
                    .incoming_us = @intCast(@as(u128, blend.incoming.frame) * 1000000 / blend.incoming.sample_rate),
                    .render_time_ns = render_time,
                    .presentation_time_ns = stamp.at(self.graph_frame + blend.offset),
                    .generation = blend.outgoing.generation,
                    .next_transition_id = next_transition_id,
                    .progress = blend.progress,
                    .mode = 1,
                    .device_clock = @intFromBool(stamp.queue_ns != null),
                });
            } else self.presented_overlap.invalidate();
            if (result.point) |sample| {
                self.current_authored_stem.store(!scene.consumer_primary.ordinary_program, .release);
                const verified = self.provenSceneStereoFronts(scene.consumer_primary);
                self.wide_voice_source_eligible.store(verified, .release);
                self.wide_pitch_source_eligible.store(verified and self.rate == DefaultRate, .release);
                const media_us = @as(u64, @intCast(@as(u128, sample.frame) * 1000000 / sample.sample_rate));
                const prior_generation = self.generation.load(.monotonic);
                if (result.promoted or sample.generation != prior_generation) {
                    const presented = scene.consumer_primary;

                    self.index.store(presented.queue_index, .release);
                    self.presented_transition.store(presented.transition_id, .release);
                    self.spectrum.reset();
                }
                self.publishMedia(media_us / 1000, if (result.promoted or sample.generation != prior_generation) scene.consumer_primary.duration_ms else null, sample.generation);
                self.graph_clock.publishTagged(.{
                    .media_time_us = media_us,
                    .graph_frame = self.graph_frame + result.point_offset,
                    .render_time_ns = render_time,
                    .generation = sample.generation,
                    .sample_rate = self.rate,
                    .latency_frames = 0,
                    .presentation_time_ns = stamp.at(self.graph_frame + result.point_offset),
                }, if (scene.consumer_primary.lane.accepted_generation == sample.generation)
                    scene.consumer_primary.transition_id
                else
                    0, stamp.queue_ns != null);
            }
            stopping = result.ended;
            if (meter_active or visual_active) {
                const stereo = if (headphones) out else spectrum_stereo[0 .. count * 2];
                if (!headphones) self.compatibility_pcm.apply(program, stereo);
                for (0..count) |frame| {
                    const left = stereo[frame * 2];
                    const right = stereo[frame * 2 + 1];
                    if (meter_active) self.spectrum.consume(left, right);
                    if (visual_active) self.spectrum.visual.capture(left, right, self.rate, self.spectrum.clock_ms);
                }
            }
            self.graph_frame += count;
            if (result.released or result.promoted or result.rejected or (transition_was_active and !scene.overlapActive()))
                self.work_ready.notify();
            // Complete the device buffer at EOF rather than presenting the
            // next track before the control worker has transferred ownership.
            offset += count;
        }
        self.publishRms(rms_active, energy, samples.len);
        if (missing or follow_starved) _ = self.underruns.fetchAdd(1, .monotonic);
        if (stopping and self.scene_exit_to_pcm.load(.acquire)) {
            self.reset_graph.store(true, .release);
            self.spectrum_reset.store(true, .release);
            self.audible_scene.store(null, .release);
            self.scene_drained.store(true, .release);
            self.work_ready.notify();
        }
        self.state.store(@backingInt(if (paused) State.paused else if (missing) State.buffering else if (stopping and !self.scene_drained.load(.acquire)) State.stopped else State.playing), .release);
        return samples.len;
    }

    fn sceneForRender(self: *Engine) ?*scenes.Session {
        const session = self.audible_scene.load(.acquire) orelse return null;
        if (self.scene_wait_for_pcm.load(.acquire)) {
            if (self.output.available() != 0 or self.graph_frame < self.graph_audible_until or
                (session.consumer_primary.queue.available() == 0 and
                    !session.consumer_primary.lane.producer_finished.load(.acquire))) return null;
            self.scene_wait_for_pcm.store(false, .release);
            self.spectrum_reset.store(true, .release);
        }
        return session;
    }

    pub fn setOutputGain(self: *Engine, gain: f32) bool {
        const idle = self.state.load(.acquire) == @backingInt(State.stopped);
        return self.output_volume.set(gain, idle);
    }

    pub fn renderDevice(self: *Engine, samples: []f32) void {
        const headphones = self.softwareHeadphoneRouteActive();
        const queue_ns = c.fa_callback_playback_queue_time_ns();
        const now = c.fa_monotonic_ns();
        // AAudio/ALSA can report remaining native queue time from the worker.
        // WASAPI's callback packet stamp is preferred whenever provided.
        const measured = self.output_delay_at.load(.acquire);
        const estimated_queue_ns = if (measured != 0 and now -| measured <= 200 * std.time.ns_per_ms)
            now +| self.output_delay_value.load(.acquire)
        else null;
        const stamp: CallbackStamp = .{
            .render_ns = now,
            .queue_ns = if (queue_ns != 0) queue_ns else estimated_queue_ns,
            .first_graph_frame = self.graph_frame,
            .rate = self.rate,
        };
        self.renderOutput(&self.callback_pcm, samples, stamp, headphones);
        self.output_volume.apply(samples, self.callback_pcm.destination_channels, self.rate);
        if (park_native_output) self.acknowledgeIdleOutput(stamp, samples.len / self.callback_pcm.destination_channels);
    }

    fn acknowledgeIdleOutput(self: *Engine, stamp: CallbackStamp, frames: usize) void {
        const state = self.state.load(.acquire);
        const paused = state == @backingInt(State.paused) and self.render_paused and
            self.ramp.value == 0 and self.graph_frame >= self.graph_audible_until;
        if (!paused and state != @backingInt(State.stopped)) {
            if (self.device_park_at.load(.monotonic) != 0) self.device_park_at.store(0, .release);
            return;
        }
        if (self.device_park_at.load(.monotonic) != 0) return;
        const submitted_until = stamp.queuedAt(stamp.first_graph_frame +| frames) orelse
            (stamp.render_ns +| 150 * std.time.ns_per_ms);
        const drain_at = @max(stamp.render_ns, submitted_until) +| 20 * std.time.ns_per_ms;
        self.device_park_at.store(drain_at, .release);
        self.work_ready.notify();
    }

    fn renderOutput(self: *Engine, mapping: *const output_sink.Mapper, samples: []f32, stamp: CallbackStamp, headphones: bool) void {
        const channels = mapping.destination_channels;
        var remaining = samples;
        while (remaining.len != 0) {
            if (self.sceneForRender()) |scene| {
                const consumed = self.renderScene(scene, remaining, mapping, stamp, headphones);
                remaining = remaining[consumed..];
                continue;
            }

            // A prepared scene can start within this callback once the last
            // rendered regular PCM (including its graph latency) is drained.
            var chunk = remaining;
            if (self.scene_wait_for_pcm.load(.acquire)) {
                const queued = self.output.available();
                const latency = if (queued != 0) self.graph_latency else self.graph_audible_until -| self.graph_frame;
                const until_handoff = queued +| latency;
                const frames = @min(chunk.len / channels, if (until_handoff == 0) graph.block_frames else until_handoff);
                chunk = chunk[0 .. frames * channels];
            }

            const filter = if (headphones and self.softwareHeadphoneRouteActive() and mapping.destination.eql(&@as(graph.Layout, .stereo))) selected: {
                const selected = self.selectedHeadphoneFilter() orelse break :selected null;
                // Do not admit an incompatible prepared graph under any
                // backend gate. Engine layout changes rebuild both banks.
                break :selected if (self.wide == null or selected.program_state.wide != null) selected else null;
            } else null;
            self.renderMapped(mapping, chunk, filter, stamp);
            remaining = remaining[chunk.len..];
        }
    }

    pub fn render(self: *Engine, samples: []f32) void {
        if (!self.enterApi()) {
            @memset(samples, 0);
            return;
        }
        defer self.leaveApi();
        if (!self.headless or samples.len % 2 != 0 or !self.manual_render_lock.tryLock()) {
            @memset(samples, 0);
            return;
        }
        defer self.manual_render_lock.unlock(control_io);
        self.renderOutput(&self.compatibility_pcm, samples, .{
            .render_ns = c.fa_monotonic_ns(),
            .queue_ns = null,
            .first_graph_frame = self.graph_frame,
            .rate = self.rate,
        }, self.softwareHeadphoneRouteActive());
        self.output_volume.apply(samples, self.compatibility_pcm.destination_channels, self.rate);
    }

    fn outputStage(self: *const Engine, mapping: *const output_sink.Mapper) *OutputStage {
        return if (mapping == &self.callback_pcm) self.callback_output else self.compatibility_output;
    }

    fn renderMapped(self: *Engine, sink: *const output_sink.Mapper, samples: []f32, filter: ?*HeadphoneFilter, stamp: CallbackStamp) void {
        self.render_route.store(if (filter != null) .pcm_headphones else .pcm, .monotonic);
        self.scene_signal.store(.pcm, .monotonic);
        self.scene_buffered_slots.store(0, .monotonic);
        const channels = sink.destination_channels;
        if (filter) |installed| {
            if (self.headphone_discontinuity.swap(false, .acq_rel)) installed.program_state.reset();
        }
        var buffer: [graph.block_frames * max_channels]f32 = undefined;
        var adapted: [graph.block_frames]?AdaptedEdge = undefined;
        var cursor: usize = 0;
        while (cursor < samples.len) {
            const frames: usize = @min(graph.block_frames, (samples.len - cursor) / channels);
            std.debug.assert(frames > 0);
            const target = samples[cursor..][0 .. frames * channels];
            const input = if (sink.identity) target else buffer[0 .. frames * sink.source_channels];
            const first = self.graph_frame;
            const pose_time = stamp.poseAt(first);
            self.renderProgram(input, adapted[0..frames], .{
                .state = if (filter != null and self.wide == null) &filter.?.program_state else null,
                .time = pose_time,
            }, stamp);
            if (filter) |installed| {
                if (self.wide != null) {
                    // The compatibility wide bus also uses a compiled Track
                    // graph. Never feed it through the stereo lane adapter.
                    installed.program_state.renderWideAt(first, pose_time, input, target);
                } else if (!sink.identity) self.outputStage(sink).render(first, input, target, null, false);
                const marker = adapted[frames - 1];
                self.render_route.store(if (marker != null and (marker.?.preserved_lanes[0] or marker.?.preserved_lanes[1]))
                    .scene_headphones
                else
                    .pcm_headphones, .monotonic);
                cursor += frames * channels;
                continue;
            }
            const stage = self.outputStage(sink);
            var run_start: usize = 0;
            while (run_start < frames) {
                const marker = adapted[run_start];
                const route: RenderRoute = if (marker != null) .scene_speakers else .pcm;
                const guard = if (marker) |edge| edge.guard else false;
                var end = run_start + 1;
                while (end < frames and (adapted[end] != null) == (marker != null) and
                    (if (adapted[end]) |edge| edge.guard else false) == guard) : (end += 1)
                {}
                stage.render(first + run_start, input[run_start * sink.source_channels .. end * sink.source_channels], target[run_start * channels .. end * channels], null, guard);
                self.render_route.store(route, .monotonic);
                run_start = end;
            }
            cursor += frames * channels;
        }
    }

    fn renderProgram(self: *Engine, samples: []f32, adapted: []?AdaptedEdge, presentation: program_presentation.Context, stamp: CallbackStamp) void {
        if (self.wide != null) self.renderProgramInner(samples, adapted, presentation, stamp, true) else self.renderProgramInner(samples, adapted, presentation, stamp, false);
    }

    fn renderProgramInner(self: *Engine, samples: []f32, adapted: []?AdaptedEdge, presentation: program_presentation.Context, stamp: CallbackStamp, comptime multichannel: bool) void {
        const program = if (multichannel) self.wide else null;
        const channels: usize = if (program) |wide| wide.channels else 2;
        const rate = self.rate;
        self.spectrum.clock_ms = @truncate(stamp.render_ns / std.time.ns_per_ms);
        @memset(samples, 0);
        const paused = self.paused.resolve(stamp.render_ns);
        if (paused != self.render_paused) {
            self.ramp.set(if (paused) 0 else 1, rate / 10);
            self.render_paused = paused;
        }
        const analyzing = !paused and self.output.available() > 0;
        const spectrum_active = self.spectrum.begin(self.spectrum.clock_ms, analyzing);
        const visual_active = self.spectrum.visual.begin(self.spectrum.clock_ms, analyzing);
        const rms_active = self.measureRms(self.spectrum.clock_ms);
        if (spectrum_active) self.spectrum.configureRate(rate);
        var energy: f64 = 0;
        var missing = false;
        var output_consumed: usize = 0;
        var cursor: usize = 0;
        while (cursor < samples.len / channels) {
            const frames: usize = @min(graph.block_frames, samples.len / channels - cursor);
            const processing = self.render_graph.atBlockBoundary();
            const fold = program != null and processing.neutral_inputs.count() != 0 and program.?.stereo_fronts != null;
            const plan = if (program != null and !fold) program.?.plan else processing;
            const changed = self.last_render_plan != plan;
            self.last_render_plan = plan;
            const reset = self.reset_graph.swap(false, .acq_rel) or self.graph_latency != plan.latency or
                (changed and plan.latency != 0);
            const reset_spectrum = self.spectrum_reset.load(.acquire) and self.spectrum_reset.swap(false, .acq_rel);
            if (reset or reset_spectrum) self.spectrum.reset();
            if (reset) {
                self.program_recovery = .{};
                self.render_separator_markers = @splat(0);
                self.rendered_edge = null;
                self.graph_latency = plan.latency;
                self.graph_floor = self.graph_frame;
                self.graph_audible_until = self.graph_frame;
                if (multichannel) self.wide_voice_mix = @splat(.{});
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
            var voice_epoch: [graph.block_frames]graph.Stereo = undefined;
            var lane_routes: [graph.block_frames]graph.Stereo = @splat(.{ 0, 0 });
            var active_epoch = self.render_input_generation;
            var wide_out: [if (multichannel) graph.block_frames * max_channels else 0]f32 = undefined;
            var wide_in: [if (multichannel) graph.block_frames * max_channels else 0]f32 = undefined;
            var wide_mix: [if (multichannel) graph.block_frames * 2 else 0]f32 = undefined;
            if (program != null) {
                @memset(wide_out[0 .. frames * channels], 0);
                @memset(wide_in[0 .. frames * channels], 0);
            }
            flags[0][0] = @floatFromInt(@intFromBool(reset));
            var requested: usize = 0;
            for (0..frames) |i| {
                const gain = self.ramp.next();
                volume[i] = .{ gain, 0 };
                controls[i] = .{ -1, 0 };
                if (program != null) {
                    wide_mix[2 * i] = -1;
                    wide_mix[2 * i + 1] = gain;
                }
                if (!paused or gain != 0) requested += 1;
            }
            const batch = self.output.beginRead(requested);
            const received = batch.len();
            const pcm_batch = if (program) |wide| wide.pcm.beginRead(received) else null;
            if (pcm_batch) |pcm| if (pcm.len() != received) unreachable;
            if (received < requested) missing = true;
            const fronts = if (program) |wide| (if (rate == separator.sample_rate) wide.stereo_fronts else null) else null;
            const target: f32 = if (fronts != null) @bitCast(self.render_nodes.stems.gain[0].load(.acquire)) else 1;
            const voice_nodes: [2]?*Async = if (fronts != null) .{
                self.wide_voices[0].load(.acquire), self.wide_voices[1].load(.acquire),
            } else .{ null, null };
            const accepted = program_presentation.Successors.decode(self.published_successors.load(.acquire));
            var incoming_identities: [graph.block_frames]u32 = @splat(0);
            var voice_source = false;
            var consumed: usize = 0;
            for (0..frames) |i| {
                voice_epoch[i] = self.render_separator_markers;
                if (paused and volume[i][0] == 0 or consumed == received) continue;
                const f = batch.at(consumed);
                const next_valid = accepted.accepts(f.incoming_identity);
                const new_overlap = next_valid and f.transition.mix >= 0;
                if (new_overlap) incoming_identities[i] = f.incoming_identity;
                if (pcm_batch) |pcm| {
                    const wide = pcm.at(consumed);
                    @memcpy(wide_out[i * channels ..][0..channels], wide[0..channels]);
                    if (new_overlap) {
                        @memcpy(wide_in[i * channels ..][0..channels], wide[channels..][0..channels]);
                        wide_mix[2 * i] = f.transition.mix;
                    }
                    if (fronts) |pair| {
                        voice_source = f.wide_voice_mask & 1 != 0;
                        for (voice_nodes, 0..) |candidate, lane| {
                            const allowed: u2 = @as(u2, 1) << @as(u1, @intCast(lane));
                            if (f.wide_voice_mask & allowed == 0 or (lane == 1 and !new_overlap)) {
                                self.wide_voice_mix[lane] = .{};
                                continue;
                            }
                            if (candidate) |node| {
                                const dest = if (lane == 0) wide_out[i * channels ..][0..channels] else wide_in[i * channels ..][0..channels];
                                const requested_gain: f32 = if (self.wide_voice_enabled[lane].load(.acquire)) target else 1;
                                self.wide_voice_mix[lane].apply(dest, pair, node.takeVocal(f.wide_voice_frame, wideVoiceEpoch(f, lane)), requested_gain, f.wide_voice_frame);
                            }
                        }
                    }
                }
                consumed += 1;
                outgoing[i] = f.pcm;
                if (next_valid) {
                    incoming[i] = f.transition.incoming;
                    controls[i] = .{ f.transition.mix, f.transition.bed_mix };
                    flags[i][1] = if (f.transition.stems) 2 + f.transition.voice_mix else if (f.transition.soundstage) 1 else 0;
                }
                const lanes = if (f.adapted) |edge| edge.preserved_lanes else [2]bool{ false, false };
                const guard = if (f.adapted) |edge| edge.guard else false;
                lane_routes[i] = .{
                    program_presentation.laneToken(if (f.lead_identity != 0) f.lead_identity - 1 else f.generation, lanes[0], guard),
                    if (new_overlap) program_presentation.laneToken(if (f.incoming_identity != 0) f.incoming_identity - 1 else f.generation +% 1, lanes[1], guard) else 0,
                };
                if (next_valid) {
                    timing[i] = f.transition.timing;
                    styles[i] = .{ @floatFromInt(f.transition.style), @floatFromInt(f.transition.drum_loop_ms) };
                }
                self.render_separator_markers = .{
                    @floatFromInt(program_presentation.laneIdentity(lane_routes[i][0])),
                    @floatFromInt(if (next_valid) f.incoming_identity else 0),
                };
                voice_epoch[i] = self.render_separator_markers;
                active_epoch = f.generation;
                source[i] = .{ .media_us = f.media_us, .duration_ms = f.duration, .epoch = f.generation, .index = f.index, .transition_id = f.transition_id, .overlap = if (next_valid) f.transition.overlap else .{}, .incoming_identity = f.incoming_identity, .adapted = f.adapted };
                self.graph_audible_until = self.graph_frame + i + plan.latency + 1;
            }
            // The render metadata identifies the actual track at each sample;
            // silence/underrun carries the prior marker rather than a new song.
            self.render_input_generation = active_epoch;
            if (pcm_batch) |pcm| {
                if (received != 0) {
                    self.wide_voice_source_eligible.store(voice_source, .release);
                    self.wide_pitch_source_eligible.store(voice_source and self.rate == DefaultRate, .release);
                }
                program.?.pcm.finishRead(pcm);
            }
            self.output.finishRead(batch);
            output_consumed += received;
            const presented_samples = samples[cursor * channels ..][0 .. frames * channels];
            var analysis: [if (multichannel) graph.block_frames * 2 else 0]f32 = undefined;
            const analysis_samples = if (program != null) analysis[0 .. frames * 2] else presented_samples;
            self.render_nodes.program_presentation = .{
                .state = presentation.state,
                .paused = self.render_paused,
                .time = if (presentation.time) |time| time.advance(@as(u64, cursor) * std.time.ns_per_s / self.rate) else null,
                .successors = accepted,
                .recovery = &self.program_recovery,
            };
            if (fold) {
                const interleaved = @import("graph/buffer.zig").interleaved;
                const pair = program.?.stereo_fronts.?;
                plan.pullPcmWithControls(self.graph_frame, frames, &.{
                    wide_out[0 .. frames * channels], wide_in[0 .. frames * channels],
                    interleaved(&controls),           interleaved(&flags),
                    interleaved(&timing),             interleaved(&volume),
                    interleaved(&styles),             interleaved(&voice_epoch),
                    interleaved(&lane_routes),
                }, &.{ &outgoing, &incoming, &controls, &flags, &timing, &volume, &styles, &voice_epoch, &lane_routes }, &.{analysis_samples});
                @memset(presented_samples, 0);
                for (0..frames) |i| {
                    presented_samples[i * channels + pair[0]] = analysis_samples[2 * i];
                    presented_samples[i * channels + pair[1]] = analysis_samples[2 * i + 1];
                }
            } else if (program != null) {
                plan.pullPcm(self.graph_frame, frames, &.{ wide_out[0 .. frames * channels], wide_in[0 .. frames * channels], wide_mix[0 .. frames * 2], @import("graph/buffer.zig").interleaved(&flags) }, &.{presented_samples});
                for (incoming_identities[0..frames], 0..) |id, i|
                    self.program_recovery.apply(presented_samples[i * channels ..][0..channels], rate, accepted, id);
                if (spectrum_active or visual_active) self.compatibility_pcm.apply(presented_samples, analysis_samples);
            } else {
                const out: []graph.Stereo = @ptrCast(presented_samples);
                plan.pull(self.graph_frame, frames, &.{ &outgoing, &incoming, &controls, &flags, &timing, &volume, &styles, &voice_epoch, &lane_routes }, &.{out});
            }
            var point: ?clock.Point = null;
            var last_duration: u64 = 0;
            const previous_generation = self.generation.load(.monotonic);
            var transition_id: u64 = 0;
            var overlap: Overlap = .{};
            var overlap_identity: u32 = 0;
            for (source[0..frames], 0..) |f, i| {
                const at = self.graph_frame + i;
                const presented = self.delayMetadata(at, plan.latency, f);
                if (presented) |frame| {
                    if (frame.epoch != self.spectrum_generation) {
                        self.spectrum.reset();
                        self.spectrum_generation = frame.epoch;
                    }
                    self.rendered_edge = frame.adapted;
                    self.scene_signal.store(if (frame.adapted) |edge| edge.signal else .pcm, .monotonic);
                    last_duration = frame.duration_ms;
                    self.index.store(frame.index, .release);
                    transition_id = frame.transition_id;
                    overlap = frame.overlap;
                    overlap_identity = frame.incoming_identity;
                    point = .{
                        .media_time_us = frame.media_us,
                        .graph_frame = at,
                        .render_time_ns = 0,
                        .generation = frame.epoch,
                        .sample_rate = rate,
                        .latency_frames = @intCast(plan.latency),
                    };
                }
                adapted[cursor + i] = self.rendered_edge;
                if (visual_active) self.spectrum.visual.capture(analysis_samples[i * 2], analysis_samples[i * 2 + 1], rate, self.spectrum.clock_ms);
                if (spectrum_active) self.spectrum.consume(analysis_samples[i * 2], analysis_samples[i * 2 + 1]);
                if (rms_active) for (presented_samples[i * channels ..][0..channels]) |sample| {
                    energy += sample * sample;
                };
            }
            if (point) |*last| {
                self.current_authored_stem.store(if (self.rendered_edge) |edge| edge.preserved_lanes[0] else false, .release);
                self.publishMedia(last.media_time_us / 1000, last_duration, last.generation);
                last.render_time_ns = stamp.render_ns;
                last.presentation_time_ns = stamp.at(last.graph_frame);
                self.graph_clock.publishTagged(last.*, transition_id, stamp.queue_ns != null);
                if (!paused and !missing and overlap.mode != 0 and accepted.accepts(overlap_identity)) {
                    self.presented_overlap.publishTagged(.{
                        .outgoing_us = last.media_time_us,
                        .incoming_us = overlap.incoming_us,
                        .render_time_ns = last.render_time_ns,
                        .presentation_time_ns = last.presentation_time_ns,
                        .generation = last.generation,
                        .next_transition_id = overlap.next_transition_id,
                        .progress = overlap.progress,
                        .mode = overlap.mode,
                        .device_clock = @intFromBool(stamp.queue_ns != null),
                    }, overlap_identity);
                } else self.presented_overlap.invalidate();
                if (last.generation != previous_generation) self.work_ready.notify();
                if (self.presented_transition.load(.monotonic) != transition_id) self.presented_transition.store(transition_id, .release);
            } else self.presented_overlap.invalidate();
            self.graph_frame += frames;
            cursor += frames;
        }
        if (output_consumed != 0) self.signalOutputConsumed(output_consumed);
        self.publishRms(rms_active, energy, samples.len);
        if (missing and !self.finished.load(.acquire)) _ = self.underruns.fetchAdd(1, .monotonic);
        const drained = self.finished.load(.acquire) and self.output.available() == 0 and self.graph_frame >= self.graph_audible_until;
        const tail_pending = park_native_output and (if (presentation.state) |presenter|
            presenter.hasContinuousTail(self.graph_frame)
        else
            false);
        const state: State = if (paused) .paused else if (drained) (if (tail_pending) .playing else .stopped) else if (missing) .buffering else .playing;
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

const TestOutput = struct {
    const Control = struct {
        running: bool = false,
        starts: usize = 0,
        stops: usize = 0,
        verified_android_id: i32 = 0,
    };
    const ops: backend.Device.Ops = .{
        .start = start,
        .stop = stop,
        .close = close,
        .presentation_delay_ns = delay,
        .unspatialized_android_route = androidRoute,
    };

    fn start(context: *anyopaque) bool {
        const control: *Control = @ptrCast(@alignCast(context));
        control.starts += 1;
        control.running = true;
        return true;
    }
    fn stop(context: *anyopaque) void {
        const control: *Control = @ptrCast(@alignCast(context));
        control.stops += 1;
        control.running = false;
    }
    fn close(context: *anyopaque) void {
        const control: *Control = @ptrCast(@alignCast(context));
        std.heap.page_allocator.destroy(control);
    }
    fn androidRoute(context: *anyopaque) i32 {
        const control: *Control = @ptrCast(@alignCast(context));
        return control.verified_android_id;
    }
    fn delay(_: *anyopaque) i64 {
        return -1;
    }
    fn open(render_callback: backend.Render, context: *anyopaque) !backend.Device {
        return automatic(render_callback, context, 48000);
    }
    fn automatic(render_callback: backend.Render, context: *anyopaque, rate: u32) !backend.Device {
        return configured(render_callback, context, .{ .sample_rate = rate });
    }
    fn openWide(render_callback: backend.Render, context: *anyopaque) !backend.Device {
        return configured(render_callback, context, .{
            .sample_rate = 48000,
            .channel_map = &.{ .front_center, .front_left, .front_right, .lfe, .side_right, .side_left },
        });
    }
    fn configured(_: backend.Render, _: *anyopaque, requested: backend.Requested) !backend.Device {
        const control = try std.heap.page_allocator.create(Control);
        control.* = .{};
        var result: backend.Device = .{
            .context = control,
            .sample_rate = requested.sample_rate,
            .ops = &ops,
        };
        result.open_formats.callback = .{
            .sample_rate = requested.sample_rate,
            .channels = @intCast(requested.channel_map.len),
            .encoding = .f32,
        };
        @memcpy(result.open_formats.callback.channel_map[0..requested.channel_map.len], requested.channel_map);
        return result;
    }
};

/// Before the first host pull no callback can retire or promote this session.
fn awaitTestScene(engine: *Engine) !void {
    const deadline = c.fa_monotonic_ns() + std.time.ns_per_s;
    while (c.fa_monotonic_ns() < deadline) {
        if (engine.audible_scene.load(.acquire)) |scene| {
            if (scene.consumer_primary.queue.available() != 0) return;
        }
        c.fa_sleep_ms(1);
    }
    return error.SceneDidNotBuffer;
}

test "verified Android opt-out prewarms but live headphone gating never restarts output" {
    const engine = try Engine.createWithDeviceFactory(std.testing.allocator, .{
        .open = TestOutput.open,
        .automatic = TestOutput.automatic,
        .configured = TestOutput.configured,
    }, 48000);
    defer engine.destroy();
    const device = engine.device.?;
    const control: *TestOutput.Control = @ptrCast(@alignCast(device.context));

    try std.testing.expect(!engine.prewarmAndroidHeadphoneHrir());
    control.verified_android_id = -1;
    try std.testing.expect(engine.prewarmAndroidHeadphoneHrir());
    try std.testing.expectEqual(@as(i32, 0), engine.unspatializedAndroidRoute());
    control.verified_android_id = 7;
    try std.testing.expectEqual(@as(i32, 7), engine.unspatializedAndroidRoute());
    try std.testing.expect(engine.preparedSceneHeadphone() != null);
    try std.testing.expect(!engine.head_pose.softwareHeadphones());
    var play: Request = .{ .kind = .play_path, .path = "zig/fixtures/tone.wav" };
    try std.testing.expect(engine.submit(&play));
    try std.testing.expect(control.running);
    const starts = control.starts;
    const stops = control.stops;

    // No filter replacement or route re-open while live, even on a dry stream.
    try std.testing.expect(!engine.prewarmAndroidHeadphoneHrir());
    try std.testing.expect(!engine.authorizeAndroidHeadphones(9, false));
    try std.testing.expect(engine.authorizeAndroidHeadphones(7, false));
    var output: [128 * 2]f32 = undefined;
    engine.renderDevice(&output);
    try std.testing.expectEqual(RenderRoute.scene_headphones, engine.render_route.load(.monotonic));
    try std.testing.expect(engine.head_pose.configure(.unclassified, .fixed, null, null));
    engine.renderDevice(&output);
    try std.testing.expectEqual(RenderRoute.scene_speakers, engine.render_route.load(.monotonic));
    try std.testing.expect(engine.device.?.context == device.context);
    try std.testing.expectEqual(starts, control.starts);
    try std.testing.expectEqual(stops, control.stops);
}

test "an output route change preserves queued media and negotiated callback shape" {
    const engine = try Engine.createWithDeviceFactory(std.testing.allocator, .{
        .open = TestOutput.open,
        .automatic = TestOutput.automatic,
        .configured = TestOutput.configured,
    }, 48000);
    defer engine.destroy();
    var play: Request = .{ .kind = .play_path, .path = "zig/fixtures/tone.wav" };
    try std.testing.expect(engine.submit(&play));

    try awaitTestScene(engine);
    var first: [128 * 2]f32 = undefined;
    engine.renderDevice(&first);
    const previous = engine.status();
    try std.testing.expect(previous.position_ms > 0);
    try std.testing.expect(engine.requestOutputRoute(.{ .channel_map = &.{ .front_center, .front_left, .front_right, .lfe, .side_right, .side_left } }));
    try std.testing.expectEqual(previous, engine.status());
    try std.testing.expectEqual(@as(u32, 48000), engine.rate);
    var next: [128 * 6]f32 = undefined;
    engine.renderDevice(&next);
    var heard = false;
    for (0..128) |idx| {
        const frame = next[idx * 6 ..][0..6];
        try std.testing.expectEqual(@as(f32, 0), frame[0]);
        try std.testing.expectEqualSlices(f32, &.{ 0, 0, 0 }, frame[3..]);
        heard = heard or frame[1] != 0 or frame[2] != 0;
    }
    try std.testing.expect(heard);
    try std.testing.expect(engine.status().position_ms > previous.position_ms);
    try std.testing.expectEqual(previous.generation, engine.status().generation);
    try std.testing.expect(!engine.requestOutputRoute(.{ .sample_rate = 44100 }));
    try std.testing.expectEqual(@as(usize, 6), engine.callback_pcm.destination_channels);
}

test "named six-channel PCM survives FFmpeg, engine rings, and a reordered output device" {
    const Raw = struct {
        bytes: []const u8,
        fn read(context: ?*anyopaque, offset: i64, output: [*]u8, limit: c_int) callconv(.c) c_int {
            const source: *@This() = @ptrCast(@alignCast(context.?));
            if (offset < 0 or offset >= source.bytes.len) return 0;
            const at: usize = @intCast(offset);
            const count = @min(@as(usize, @intCast(limit)), source.bytes.len - at);
            @memcpy(output[0..count], source.bytes[at..][0..count]);
            return @intCast(count);
        }
        fn size(context: ?*anyopaque) callconv(.c) i64 {
            const source: *@This() = @ptrCast(@alignCast(context.?));
            return @intCast(source.bytes.len);
        }
        fn noop(_: ?*anyopaque) callconv(.c) void {}
    };
    const frames = 2048;
    const channels: usize = 6;
    const payload = frames * channels * 2;
    var wave: [68 + payload]u8 = @splat(0);
    @memcpy(wave[0..4], "RIFF");
    std.mem.writeInt(u32, wave[4..8], @intCast(wave.len - 8), .little);
    @memcpy(wave[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, wave[16..20], 40, .little);
    std.mem.writeInt(u16, wave[20..22], 0xfffe, .little); // WAVE_FORMAT_EXTENSIBLE
    std.mem.writeInt(u16, wave[22..24], channels, .little);
    std.mem.writeInt(u32, wave[24..28], 48000, .little);
    std.mem.writeInt(u32, wave[28..32], 48000 * channels * 2, .little);
    std.mem.writeInt(u16, wave[32..34], channels * 2, .little);
    std.mem.writeInt(u16, wave[34..36], 16, .little);
    std.mem.writeInt(u16, wave[36..38], 22, .little);
    std.mem.writeInt(u16, wave[38..40], 16, .little);
    std.mem.writeInt(u32, wave[40..44], 0x60f, .little); // FL FR FC LFE SL SR
    @memcpy(wave[44..60], &[_]u8{ 1, 0, 0, 0, 0, 0, 16, 0, 128, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 });
    @memcpy(wave[60..64], "data");
    std.mem.writeInt(u32, wave[64..68], payload, .little);
    for (0..frames) |frame| for (0..channels) |channel| {
        const offset = 68 + (frame * channels + channel) * 2;
        std.mem.writeInt(i16, wave[offset..][0..2], @intCast((1 + channel) * 2000), .little);
    };
    var headless_input: Raw = .{ .bytes = &wave };
    {
        const headset = try Engine.createWithRate(std.testing.allocator, true, 48000);
        defer headset.destroy();
        try std.testing.expect(headset.head_pose.configure(.software_headphones, .fixed, null, null));
        try std.testing.expect(headset.useBuiltinHeadphoneHrir());
        var source_request: Request = .{
            .kind = .play_source,
            .a = 1,
            .source = .{ .context = &headless_input, .read_at = Raw.read, .get_size = Raw.size, .cancel = Raw.noop, .close = Raw.noop },
        };
        try std.testing.expect(headset.submit(&source_request));
        var pair: [128 * 2]f32 = undefined;
        for (0..200) |_| {
            headset.renderDevice(&pair);
            if (headset.status().position_ms > 0) break;
            c.fa_sleep_ms(1);
        }
        const scene = headset.audible_scene.load(.acquire).?;
        const bed = switch (scene.consumer_primary.queue.limits.format) {
            .pcm, .channel_bed => |layout| layout,
            else => return error.ExpectedConventionalBed,
        };
        try std.testing.expectEqualSlices(graph.Speaker, &.{ .front_left, .front_right, .front_center, .lfe, .side_left, .side_right }, bed.speakers());
        try std.testing.expectEqual(RenderRoute.scene_headphones, headset.render_route.load(.monotonic));
        try std.testing.expect(headset.status().position_ms > 0);
    }
    var source: Raw = .{ .bytes = &wave };
    const engine = try Engine.createWithDeviceFactory(std.testing.allocator, .{
        .open = TestOutput.open,
        .automatic = TestOutput.automatic,
        .configured = TestOutput.configured,
    }, 0);
    defer engine.destroy();
    try std.testing.expect(engine.wide == null);
    try std.testing.expect(engine.requestOutputRoute(.{ .channel_map = &.{ .front_center, .front_left, .front_right, .lfe, .side_right, .side_left } }));
    var play: Request = .{
        .kind = .play_source,
        .a = 1,
        .source = .{ .context = &source, .read_at = Raw.read, .get_size = Raw.size, .cancel = Raw.noop, .close = Raw.noop },
    };
    try std.testing.expect(engine.submit(&play));
    try std.testing.expectEqual(@as(usize, 6), engine.wide.?.channels);
    try awaitTestScene(engine);
    var samples: [128 * channels]f32 = undefined;
    engine.renderDevice(&samples);
    for ([_]usize{ 3, 1, 2, 4, 6, 5 }, samples[0..channels]) |source_lane, sample| {
        const expected = @as(f32, @floatFromInt(source_lane * 2000)) / 32768;
        try std.testing.expectApproxEqAbs(expected, sample, 0.00001);
    }
    const previous = engine.status();
    try std.testing.expect(engine.requestOutputRoute(.{ .channel_map = &.{ .front_left, .front_right } }));
    try std.testing.expectEqual(previous, engine.status());
    var stereo: [128 * 2]f32 = undefined;
    engine.renderDevice(&stereo);
    try std.testing.expect(stereo[0] > samples[1]);
    try std.testing.expect(stereo[1] > samples[2]);
    try std.testing.expect(engine.status().position_ms > previous.position_ms);
    try std.testing.expectEqual(previous.generation, engine.status().generation);
}

test "live headphone render requires explicit software route and obeys system bypass" {
    const engine = try Engine.createWithDeviceFactory(std.testing.allocator, .{
        .open = TestOutput.open,
        .automatic = TestOutput.automatic,
        .configured = TestOutput.configured,
    }, 48000);
    defer engine.destroy();
    var bank: [60]u8 = @splat(0);
    @memcpy(bank[0..8], "FAHRIR01");
    std.mem.writeInt(u32, bank[8..12], 48000, .little);
    std.mem.writeInt(u32, bank[12..16], 2, .little);
    std.mem.writeInt(u32, bank[16..20], 1, .little);
    const measurements = [_]f32{ 0.8660254, 0.5, 0, 0.75, 0, 0.8660254, -0.5, 0, 0.75, 0 };
    for (measurements, 0..) |value, i| std.mem.writeInt(u32, bank[20 + 4 * i ..][0..4], @bitCast(value), .little);
    try std.testing.expect(!engine.setHeadphoneHrir(&bank));
    try std.testing.expect(engine.head_pose.configure(.software_headphones, .fixed, null, null));
    try std.testing.expect(engine.setHeadphoneHrir(&bank));

    var play: Request = .{ .kind = .play_path, .path = "zig/fixtures/tone.wav" };
    try std.testing.expect(engine.submit(&play));
    try awaitTestScene(engine);
    try std.testing.expectEqual(
        @as(?*const hrtf.Bank, &engine.headphone.?.bank),
        engine.audible_scene.load(.acquire).?.config.bank,
    );
    var samples: [128 * 2]f32 = undefined;
    engine.renderDevice(&samples);
    var left = false;
    for (0..128) |i| {
        left = left or samples[2 * i] != 0;
        try std.testing.expectEqual(@as(f32, 0), samples[2 * i + 1]);
    }
    try std.testing.expect(left);
    try std.testing.expect(engine.head_pose.configure(.system_spatialized, .fixed, null, null));
    engine.renderDevice(&samples);
    var right = false;
    for (0..128) |i| right = right or samples[2 * i + 1] != 0;
    try std.testing.expect(right);
    // The live Scene owns borrows to this bank, even while system playback
    // bypasses it. Clearing must fail safely until the borrowed state retires.
    try std.testing.expect(!engine.setHeadphoneHrir(null));
    try std.testing.expectEqual(@as(u32, @intFromError(error.SceneRendererInUse)), engine.last_error.load(.acquire));
    var stop_request: Request = .{ .kind = .stop };
    try std.testing.expect(engine.submit(&stop_request));
    try std.testing.expect(engine.setHeadphoneHrir(null));
}

test "official IAMF first-order scene plays through the live Engine and resumes a scheduled media clock" {
    const environment = struct {
        extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;
    };
    const directory = environment.getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/test_000038.iamf", .{std.mem.span(directory)}, 0);
    defer std.testing.allocator.free(path);
    const engine = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer engine.destroy();
    var play: Request = .{ .kind = .play_path, .path = path, .b = 1 };
    try std.testing.expect(engine.submit(&play));
    try std.testing.expect(engine.scene != null);
    const timeout = c.fa_monotonic_ns() + std.time.ns_per_s;
    while (engine.scene.?.primary.queue.available() == 0 and c.fa_monotonic_ns() < timeout) c.fa_sleep_ms(1);
    try std.testing.expect(engine.scene.?.primary.queue.available() != 0);
    var samples: [128 * 2]f32 = undefined;
    engine.render(&samples);
    try std.testing.expectEqual(@as(u64, 0), engine.status().position_ms);
    engine.scheduleResume(c.fa_monotonic_ns());
    var energy: f64 = 0;
    for (0..100) |_| {
        engine.render(&samples);
        for (samples) |sample| energy += sample * sample;
        if (energy > 0 and engine.status().position_ms > 0) break;
        c.fa_sleep_ms(1);
    }
    try std.testing.expect(energy > 0);
    try std.testing.expect(engine.status().position_ms > 0);
    try std.testing.expectEqual(@as(u32, 0), engine.status().paused);
}

test "two reference IAMF scenes crossfade and retire the original leased lane" {
    const environment = struct {
        extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;
    };
    const directory = environment.getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const first_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/test_000038.iamf", .{std.mem.span(directory)}, 0);
    defer std.testing.allocator.free(first_path);
    const second_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/test_000042.iamf", .{std.mem.span(directory)}, 0);
    defer std.testing.allocator.free(second_path);
    const engine = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer engine.destroy();
    var fade: Request = .{ .kind = .crossfade, .a = 80 };
    try std.testing.expect(engine.submit(&fade));
    var first: Request = .{ .kind = .play_path, .path = first_path };
    try std.testing.expect(engine.submit(&first));
    try std.testing.expect(engine.scene != null);
    const initial = engine.status().generation;
    var next: Request = .{ .kind = .add_path, .path = second_path };
    try std.testing.expect(engine.submit(&next));
    var pcm: [512 * 2]f32 = undefined;
    var previous_position: u64 = 0;
    var turned = false;
    for (0..2000) |_| {
        engine.render(&pcm);
        const current = engine.status();
        if (current.generation != initial) {
            turned = true;
            try std.testing.expect(current.position_ms > 0);
            break;
        }
        try std.testing.expect(current.position_ms >= previous_position);
        previous_position = current.position_ms;
        c.fa_sleep_ms(1);
    }
    try std.testing.expect(turned);
    try std.testing.expectEqual(initial + 1, engine.status().generation);
    try std.testing.expect(!engine.source_failed.load(.acquire));
}

test "official native TrueHD scene keeps authored media clock on fractional 44.1 kHz output" {
    const environment = struct {
        extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;
    };
    const directory = environment.getenv("FA_TRUEHD_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/fate.atmos.thd", .{std.mem.span(directory)}, 0);
    defer std.testing.allocator.free(path);
    const engine = try Engine.createWithRate(std.testing.allocator, true, 44100);
    defer engine.destroy();
    var play: Request = .{ .kind = .play_path, .path = path };
    try std.testing.expect(engine.submit(&play));
    const session = engine.scene orelse return error.ExpectedNativeTrueHdScene;
    try std.testing.expectEqual(@as(u32, 48000), session.primary.queue.limits.sample_rate);
    try std.testing.expect(session.primary.queue.limits.format == .objects);
    try std.testing.expectEqual(@as(u32, 44100), session.primary.lane.outputRate());
    var pcm: [256 * 2]f32 = undefined;
    var energy: f64 = 0;
    var previous: u64 = 0;
    for (0..160) |_| {
        engine.render(&pcm);
        for (pcm) |sample| energy += sample * sample;
        const status = engine.status();
        try std.testing.expect(status.position_ms >= previous);
        previous = status.position_ms;
        if (energy > 0 and previous > 20) break;
        c.fa_sleep_ms(1);
    }
    try std.testing.expect(energy > 0 and previous > 20);
    const point = engine.presentationClock() orelse return error.ExpectedPresentationPoint;
    try std.testing.expectEqual(@as(u32, 44100), point.sample_rate);
    try std.testing.expectEqual(previous, point.media_time_us / 1000);
}

test "built-in measured HRTF renders only on an approved stereo route" {
    const a = std.testing.allocator;
    const engine = try Engine.createWithDeviceFactory(a, .{
        .open = TestOutput.open,
        .automatic = TestOutput.automatic,
        .configured = TestOutput.configured,
    }, 48000);
    defer engine.destroy();
    try std.testing.expect(engine.headphone == null);
    try std.testing.expect(!engine.useBuiltinHeadphoneHrir());
    try std.testing.expect(engine.head_pose.configure(.software_headphones, .fixed, null, null));
    try std.testing.expect(engine.useBuiltinHeadphoneHrir());
    const bank = &engine.headphone.?.bank;
    try std.testing.expectEqual(@as(u32, 48000), bank.sample_rate);
    try std.testing.expect(bank.model == .measured_grid);
    try std.testing.expectEqual(@as(usize, 0), bank.directions.len);
    try std.testing.expectEqual(@as(usize, 354 * 96), bank.impulse.len);
    try std.testing.expectEqual(@as(usize, 96), bank.taps);
    // The analytic model is defined at all six virtual-speaker axes.
    {
        var hoa = try @import("spatial/ambisonic_binaural.zig").Binaural.init(a, 1, bank, 48000, 128);
        defer hoa.deinit(a);
    }
    var play: Request = .{ .kind = .play_path, .path = "zig/fixtures/tone.wav" };
    try std.testing.expect(engine.submit(&play));
    try awaitTestScene(engine);
    var samples: [256 * 2]f32 = undefined;
    engine.renderDevice(&samples);
    try std.testing.expectEqual(RenderRoute.scene_headphones, engine.render_route.load(.monotonic));
    var energies: [2]f32 = .{ 0, 0 };
    for (samples, 0..) |value, i| {
        try std.testing.expect(std.math.isFinite(value));
        energies[i % 2] += value * value;
    }
    try std.testing.expect(energies[0] > 0.00001 and energies[1] > 0.00001);
    try std.testing.expect(engine.head_pose.configure(.system_spatialized, .fixed, null, null));
    try std.testing.expect(!engine.useBuiltinHeadphoneHrir());
    engine.renderDevice(&samples);
    try std.testing.expectEqual(RenderRoute.scene_speakers, engine.render_route.load(.monotonic));
    // The live Scene owns borrows to this bank, even while system playback
    // bypasses it. Clearing must fail safely until the borrowed state retires.
    try std.testing.expect(!engine.setHeadphoneHrir(null));
    try std.testing.expectEqual(@as(u32, @intFromError(error.SceneRendererInUse)), engine.last_error.load(.acquire));
    var stop_request: Request = .{ .kind = .stop };
    try std.testing.expect(engine.submit(&stop_request));
    try std.testing.expect(engine.setHeadphoneHrir(null));
    try std.testing.expect(engine.headphone == null);
}

test "seek and stop invalidate the C-facing presentation point until another frame renders" {
    const engine = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer engine.destroy();
    var play: Request = .{ .kind = .play_path, .path = "zig/fixtures/tone.wav" };
    try std.testing.expect(engine.submit(&play));
    var out: [512]f32 = undefined;
    for (0..200) |_| {
        engine.render(&out);
        if (engine.presentationClock() != null) break;
        c.fa_sleep_ms(1);
    }
    try std.testing.expect(engine.presentationClock() != null);
    var seek: Request = .{ .kind = .seek, .a = 100 };
    try std.testing.expect(engine.submit(&seek));
    try std.testing.expectEqual(@as(?clock.Point, null), engine.presentationClock());
    var stop_request: Request = .{ .kind = .stop };
    try std.testing.expect(engine.submit(&stop_request));
    try std.testing.expectEqual(@as(?clock.Point, null), engine.presentationClock());
}

test "ordinary PCM to IAMF and back selects a renderer independently of predecessor" {
    const environment = struct {
        extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;
    };
    const dir = environment.getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const hoa = try std.fmt.allocPrintSentinel(a, "{s}/test_000003.iamf", .{std.mem.span(dir)}, 0);
    defer a.free(hoa);
    const engine = try Engine.createWithRate(a, true, 48000);
    defer engine.destroy();
    var play: Request = .{ .kind = .play_path, .path = "zig/fixtures/tone.wav" };
    var next: Request = .{ .kind = .add_path, .path = hoa };
    var last: Request = .{ .kind = .add_path, .path = play.path };
    try std.testing.expect(engine.submit(&play));
    try std.testing.expect(engine.submit(&next));
    try std.testing.expect(engine.submit(&last));
    var pcm: [256 * 2]f32 = undefined;
    var saw_conventional = false;
    var saw_scene = false;
    var saw_return = false;
    for (0..1500) |_| {
        engine.render(&pcm);
        const index = engine.index.load(.acquire);
        const route = engine.render_route.load(.monotonic);
        const format = engine.scene_signal.load(.monotonic);
        if (index == 0 and route == .scene_speakers and format == .pcm) saw_conventional = true;
        if (index == 1 and route == .scene_speakers and format == .ambisonics) saw_scene = true;
        if (index == 2 and route == .scene_speakers and format == .pcm) {
            saw_return = true;
            break;
        }
        c.fa_sleep_ms(1);
    }
    try std.testing.expect(saw_conventional and saw_scene and saw_return);
}

test "scene applies host replay gain and spectrum demand" {
    const environment = struct {
        extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;
    };
    const dir = environment.getenv("FA_IAMF_CONFORMANCE_DIR") orelse return error.SkipZigTest;
    const a = std.testing.allocator;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/test_000038.iamf", .{std.mem.span(dir)}, 0);
    defer a.free(path);
    var energies: [2]f64 = @splat(0);
    for (&energies, 0..) |*sum, i| {
        const engine = try Engine.createWithRate(a, true, 48000);
        defer engine.destroy();
        var add_request: Request = .{ .kind = .add_path, .path = path };
        var gain_request: Request = .{ .kind = .gain, .a = 0, .value = -12 };
        var gain_on: Request = .{ .kind = .gain_enabled, .a = @intCast(i) };
        var select: Request = .{ .kind = .select, .a = 0 };
        try std.testing.expect(engine.submit(&add_request));
        try std.testing.expect(engine.submit(&gain_request));
        try std.testing.expect(engine.submit(&gain_on));
        try std.testing.expect(engine.submit(&select));
        const lane = engine.scene.?.primary;
        const timeout = c.fa_monotonic_ns() + std.time.ns_per_s;
        while (lane.queue.available() < lane.queue.capacity() and
            !lane.lane.producer_finished.load(.acquire) and c.fa_monotonic_ns() < timeout) c.fa_sleep_ms(1);
        var out: [256 * 2]f32 = undefined;
        var active = false;
        var remaining: usize = 4096;
        var last_media_us: ?u64 = null;
        for (0..300) |_| {
            // Issue demand on every pass. Exclude underrun zeros and take
            // exactly the same prefix of media frames for each gain setting.
            if (engine.presentedSpectrum().sequence != 0) active = true;
            const first_graph = engine.graph_frame;
            engine.render(&out);
            if (engine.presentationClock()) |point| {
                if (point.graph_frame >= first_graph and remaining != 0) {
                    const presented: usize = @intCast(point.graph_frame - first_graph + 1);
                    const frames = @min(remaining, presented);
                    if (last_media_us) |old| {
                        const delta = point.media_time_us - old;
                        const wanted = @as(u64, presented) * std.time.us_per_s / 48000;
                        try std.testing.expect(@abs(@as(i64, @intCast(delta)) - @as(i64, @intCast(wanted))) <= 1);
                    }
                    last_media_us = point.media_time_us;
                    for (out[0 .. frames * 2]) |x| sum.* += @as(f64, x) * x;
                    remaining -= frames;
                }
            }
            if (active and remaining == 0) break;
            c.fa_sleep_ms(1);
        }
        try std.testing.expectEqual(@as(usize, 0), remaining);
        try std.testing.expect(active and sum.* > 0);
    }
    try std.testing.expectApproxEqRel(@as(f64, dsp.gain(-12)), @sqrt(energies[1] / energies[0]), 0.01);
}

test "PCM to a ready scene crosses the join within an unaligned callback" {
    const engine = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer engine.destroy();
    const a = std.testing.allocator;
    const pending = try scenes.Session.create(a, .{ .sample_rate = 48000, .layout = .stereo }, .{ .pcm = .stereo }, 48000, 2, .world_locked, .{});
    defer pending.destroy();
    const incoming: [64]f32 = @splat(-0.25);
    try pending.primary.queue.tryPushTagged(2, .{ .sample_rate = 48000, .first_media_frame = 0, .frames = 32, .payload = .{ .pcm = .{ .layout = .stereo, .interleaved = &incoming } } });
    pending.primary.duration_ms = 1;
    pending.primary.queue_index = 1;
    var lead: [37]Frame = undefined;
    for (&lead, 0..) |*f, i| f.* = .{
        .pcm = .{ 0.25, 0.25 },
        .transition = .{},
        .media_us = i * 1000000 / 48000,
        .duration = 1,
        .generation = 1,
        .index = 0,
        .transition_id = 0,
    };
    try std.testing.expectEqual(lead.len, engine.output.push(&lead));
    engine.scene_wait_for_pcm.store(true, .release);
    engine.audible_scene.store(pending, .release);
    defer engine.audible_scene.store(null, .release);
    var out: [128]f32 = undefined;
    engine.render(&out);
    for (out[0..74]) |x| try std.testing.expectEqual(@as(f32, 0.25), x);
    for (out[74..]) |x| try std.testing.expectEqual(@as(f32, -0.25), x);
    try std.testing.expectEqual(@as(i32, 1), engine.index.load(.acquire));
    try std.testing.expectEqual(@as(u64, 2), engine.status().generation);
}

test "spatial stereo peaks are bounded after room returns while dry PCM is exact" {
    const Raw = struct {
        input: []const u8,
        fn read(context: ?*anyopaque, offset: i64, output: [*]u8, limit: c_int) callconv(.c) c_int {
            const source: *@This() = @ptrCast(@alignCast(context.?));
            if (offset < 0 or offset >= source.input.len or limit <= 0) return 0;
            const at: usize = @intCast(offset);
            const count = @min(@as(usize, @intCast(limit)), source.input.len - at);
            @memcpy(output[0..count], source.input[at..][0..count]);
            return @intCast(count);
        }
        fn size(context: ?*anyopaque) callconv(.c) i64 {
            const source: *@This() = @ptrCast(@alignCast(context.?));
            return @intCast(source.input.len);
        }
        fn noop(_: ?*anyopaque) callconv(.c) void {}
    };
    const n = 4096;
    const stimuli = [_]struct { f: f32, amp: f32, phase: f32 }{
        .{ .f = 93.75, .amp = 0.40, .phase = 0 }, // Quiet before any gain reduction.
        .{ .f = 93.75, .amp = 0.96, .phase = 0 }, // Coherent kick/bass.
        .{ .f = 3339.84375, .amp = 0.96, .phase = 0 }, // Coherent upper-mid peak.
        .{ .f = 3339.84375, .amp = 0.96, .phase = std.math.pi },
        .{ .f = 4410, .amp = 0.96, .phase = 0.5 }, // Partial correlation.
    };
    const bytes = 4 * n * stimuli.len;
    const a = std.testing.allocator;
    const wave = try a.alloc(u8, 44 + bytes);
    defer a.free(wave);
    @memcpy(wave[0..4], "RIFF");
    std.mem.writeInt(u32, wave[4..8], @intCast(wave.len - 8), .little);
    @memcpy(wave[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, wave[16..20], 16, .little);
    std.mem.writeInt(u16, wave[20..22], 1, .little);
    std.mem.writeInt(u16, wave[22..24], 2, .little);
    std.mem.writeInt(u32, wave[24..28], 48000, .little);
    std.mem.writeInt(u32, wave[28..32], 48000 * 4, .little);
    std.mem.writeInt(u16, wave[32..34], 4, .little);
    std.mem.writeInt(u16, wave[34..36], 16, .little);
    @memcpy(wave[36..40], "data");
    std.mem.writeInt(u32, wave[40..44], bytes, .little);
    for (stimuli, 0..) |input, j| {
        for (0..n) |i| {
            const ramp = @min(1, @as(f32, @floatFromInt(@min(i, n - 1 - i))) / 128);
            const phase = 2 * std.math.pi * input.f * @as(f32, @floatFromInt(i)) / 48_000;
            for ([_]f32{ 0, input.phase }, 0..) |diff, ear| {
                const x = input.amp * ramp * @sin(phase + diff);
                const offset = 44 + 4 * (j * n + i) + 2 * ear;
                std.mem.writeInt(i16, wave[offset..][0..2], @intFromFloat(x * 32768), .little);
            }
        }
    }
    for ([_]enum { dry, analytic, measured, early, late }{ .dry, .analytic, .measured, .early, .late }) |variant| {
        const p = try Engine.createWithDeviceFactory(a, .{ .open = TestOutput.open, .automatic = TestOutput.automatic, .configured = TestOutput.configured }, 48000);
        defer p.destroy();
        // Keep this differential PCM test specifically on the final Program
        // graph. With no successor queued these modes cannot mix the WAV.
        var fade: Request = .{ .kind = .crossfade, .a = 100 };
        var soundstage: Request = .{ .kind = .soundstage, .a = 1 };
        try std.testing.expect(p.submit(&fade) and p.submit(&soundstage));
        if (variant != .dry) {
            try std.testing.expect(p.head_pose.configure(.software_headphones, .fixed, null, null));
            try std.testing.expect(p.useBuiltinHeadphoneHrir());
            const filter = p.headphone.?;
            if (variant == .analytic) {
                var previous = filter.bank;
                filter.bank = try hrtf.Bank.analytic(p.rate);
                const state = program_presentation.State.init(
                    a,
                    p.programLayout(),
                    p.rate,
                    &filter.bank,
                    &p.head_pose.provider,
                    &p.room_strength,
                ) catch |err| {
                    filter.bank.deinit(a);
                    filter.bank = previous;
                    return err;
                };
                filter.program_state.deinit(a);
                previous.deinit(a);
                filter.program_state = state;
            }
            if (variant == .measured) {
                // Repackage the two real source HRTFs as an explicit bank.
                // That leaves the direct reference independent of whether
                // ingress is owned by the scene or final Program node.
                const bank = &p.headphone.?.bank;
                const directions: [2]hrtf.Direction = .{ .{ .x = 0.8660254, .y = 0.5, .z = 0 }, .{ .x = 0.8660254, .y = -0.5, .z = 0 } };
                var fixture: [20 + 2 * (12 + 96 * 8)]u8 = @splat(0);
                @memcpy(fixture[0..8], "FAHRIR01");
                std.mem.writeInt(u32, fixture[8..12], 48000, .little);
                std.mem.writeInt(u32, fixture[12..16], 2, .little);
                std.mem.writeInt(u32, fixture[16..20], 96, .little);
                for (directions, 0..) |d, i| {
                    const row = 20 + i * (12 + 96 * 8);
                    for ([_]f32{ d.x, d.y, d.z }, 0..) |coord, j|
                        std.mem.writeInt(u32, fixture[row + 4 * j ..][0..4], @bitCast(coord), .little);
                    var taps: [96]hrtf.Stereo = undefined;
                    bank.filter(d, &taps);
                    for (taps, 0..) |pair, j| for (pair, 0..) |value, ear|
                        std.mem.writeInt(u32, fixture[row + 12 + 8 * j + 4 * ear ..][0..4], @bitCast(value), .little);
                }
                try std.testing.expect(p.setHeadphoneHrir(&fixture));
            }
            if (variant == .late) p.room_strength.set(1);
        }
        var reference_taps: [2][96]hrtf.Stereo = undefined;
        if (variant == .measured) {
            const bank = &p.headphone.?.bank;
            try std.testing.expectEqual(@as(usize, 96), bank.taps);
            bank.filter(.{ .x = 0.8660254, .y = 0.5, .z = 0 }, &reference_taps[0]);
            bank.filter(.{ .x = 0.8660254, .y = -0.5, .z = 0 }, &reference_taps[1]);
        }
        var raw: Raw = .{ .input = wave };
        var play: Request = .{ .kind = .play_source, .a = 1, .b = 1, .source = .{ .context = &raw, .read_at = Raw.read, .get_size = Raw.size, .cancel = Raw.noop, .close = Raw.noop } };
        try std.testing.expect(p.submit(&play));
        p.scheduleResume(c.fa_monotonic_ns());
        // Test the already-playing path, not the 100 ms play fade-in.
        p.render_paused = false;
        p.ramp.set(1, 0);
        const deadline = c.fa_monotonic_ns() + 4 * std.time.ns_per_s;
        var peaks: [stimuli.len]f32 = @splat(0);
        for (0..n * stimuli.len / 128) |block| {
            var buffered = false;
            while (c.fa_monotonic_ns() < deadline) {
                if (p.audible_scene.load(.acquire)) |scene| {
                    if (scene.consumer_primary.queue.available() != 0) {
                        buffered = true;
                        break;
                    }
                } else if (p.output.available() >= 128) {
                    buffered = true;
                    break;
                }
                c.fa_sleep_ms(1);
            }
            try std.testing.expect(buffered);
            var samples: [256]f32 = undefined;
            p.renderDevice(&samples);
            const route = p.render_route.load(.monotonic);
            try std.testing.expect(if (variant == .dry) route == .pcm or route == .scene_speakers else route == .pcm_headphones or route == .scene_headphones);
            const segment = block / (n / 128);
            for (0..128) |i| {
                const frame = block * 128 + i;
                if (frame % n < 256 or frame % n >= n - 256) continue;
                for (0..2) |ear| {
                    const v = samples[i * 2 + ear];
                    try std.testing.expect(std.math.isFinite(v));
                    peaks[segment] = @max(peaks[segment], @abs(v));
                    if (variant != .dry) try std.testing.expect(@abs(v) <= PeakGuard.ceiling + 0.000001);
                    if (variant == .measured and segment == 0) {
                        // Quiet output naturally needs no protection. Compare
                        // the actual callback to the two-source linear sum.
                        var reference: f64 = 0;
                        for (reference_taps, 0..) |filter, channel| {
                            for (filter, 0..) |pair, tap_index| {
                                const q = 44 + (frame - tap_index) * 4 + channel * 2;
                                const original = std.mem.readInt(i16, wave[q..][0..2], .little);
                                reference += @as(f64, pair[ear]) * @as(f64, @floatFromInt(original)) / 32768;
                            }
                        }
                        try std.testing.expectApproxEqAbs(reference, @as(f64, v), 0.000003);
                    }
                    if (variant == .dry) {
                        const q = 44 + frame * 4 + ear * 2;
                        const original = std.mem.readInt(i16, wave[q..][0..2], .little);
                        try std.testing.expectEqual(@as(f32, @floatFromInt(original)) / 32768, v);
                    }
                }
            }
        }
        if (variant == .measured) {
            // The quiet correlated segment must remain audible at its original level.
            try std.testing.expect(peaks[0] > 0.50 and peaks[0] < 0.60);
        }
        if (variant == .early or variant == .late)
            try std.testing.expect(peaks[1] > PeakGuard.knee and peaks[2] > PeakGuard.knee);
    }
}

test "AutoMix admits a local object successor and a PCM successor at a different rate" {
    const env = struct {
        extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;
    };
    const path = env.getenv("FA_OBJECT_MUSIC") orelse return error.SkipZigTest;
    for ([_]bool{ false, true }) |reverse| {
        const engine = try Engine.createWithRate(std.testing.allocator, true, 44100);
        defer engine.destroy();
        var fade: Request = .{ .kind = .crossfade, .a = 300 };
        var auto: Request = .{ .kind = .soundstage, .a = 1 };
        try std.testing.expect(engine.submit(&fade) and engine.submit(&auto));
        var first: Request = .{ .kind = .play_path, .path = if (reverse) std.mem.span(path) else "zig/fixtures/tone.wav" };
        var next: Request = .{ .kind = .add_path, .path = if (reverse) "zig/fixtures/tone.wav" else std.mem.span(path) };
        try std.testing.expect(engine.submit(&first));
        try std.testing.expect(engine.submit(&next));
        if (reverse) {
            var seek: Request = .{ .kind = .seek, .a = @intCast(engine.status().duration_ms -| 1600) };
            try std.testing.expect(engine.submit(&seek));
        }
        var output: [512 * 2]f32 = undefined;
        var objects = false;
        const deadline = c.fa_monotonic_ns() + 10 * std.time.ns_per_s;
        while (c.fa_monotonic_ns() < deadline) {
            engine.render(&output);
            objects = objects or engine.scene_signal.load(.monotonic) == .objects;
            if (engine.index.load(.acquire) == 1 and objects) break;
            c.fa_sleep_ms(1);
        }
        try std.testing.expect(objects);
        try std.testing.expectEqual(@as(i32, 1), engine.index.load(.acquire));
        try std.testing.expect(engine.executed_span_ms.load(.monotonic) > 0);
        try std.testing.expect(engine.mix_fallback.load(.monotonic) != .incompatible_pipeline);
    }
}

test "enabling separation does not send authored headphone audio into a neutral stem model" {
    const env = struct {
        extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;
    };
    const path = env.getenv("FA_OBJECT_MUSIC") orelse return error.SkipZigTest;
    const Probe = struct {
        active: std.atomic.Value(bool) = .init(false),
        fn infer(ctx: ?*anyopaque, input: *const [separator.input_size]f32, output: *[separator.output_size]f32, _: bool) callconv(.c) bool {
            const probe: *@This() = @ptrCast(@alignCast(ctx.?));
            @memset(output, 0);
            for (input) |value| if (@abs(value) > 0.00001) {
                probe.active.store(true, .release);
                break;
            };
            return true;
        }
        fn close(_: ?*anyopaque) callconv(.c) void {}
    };
    var probe: Probe = .{};
    const engine = try Engine.createWithRate(std.testing.allocator, true, 44100);
    defer engine.destroy();
    try std.testing.expect(engine.head_pose.configure(.software_headphones, .fixed, null, null));
    try std.testing.expect(engine.useBuiltinHeadphoneHrir());
    var first: Request = .{ .kind = .play_path, .path = std.mem.span(path) };
    try std.testing.expect(engine.submit(&first));
    var output: [512 * 2]f32 = undefined;
    const deadline = c.fa_monotonic_ns() + 12 * std.time.ns_per_s;
    while (engine.status().position_ms < 100 and c.fa_monotonic_ns() < deadline) {
        engine.renderDevice(&output);
        c.fa_sleep_ms(2);
    }
    try std.testing.expectEqual(SceneSignal.objects, engine.scene_signal.load(.monotonic));
    try std.testing.expectEqual(RenderRoute.scene_headphones, engine.render_route.load(.monotonic));
    const before = engine.status();
    var enable: Request = .{ .kind = .separator, .separator_model = .{ .context = &probe, .infer = Probe.infer, .close = Probe.close } };
    try std.testing.expect(engine.submit(&enable));
    while (c.fa_monotonic_ns() < deadline and engine.status().position_ms < before.position_ms + 200) {
        engine.renderDevice(&output);
        c.fa_sleep_ms(2);
    }
    try std.testing.expectEqual(RenderRoute.scene_headphones, engine.render_route.load(.monotonic));
    try std.testing.expectEqual(before.generation, engine.status().generation);
    try std.testing.expect(engine.status().position_ms >= before.position_ms + 200);
    var disable: Request = .{ .kind = .separator };
    try std.testing.expect(engine.submit(&disable));
    while (c.fa_monotonic_ns() < deadline and engine.processingLatencyMs() != 0) c.fa_sleep_ms(1);
    try std.testing.expectEqual(@as(u32, 0), engine.processingLatencyMs());
    try std.testing.expect(!probe.active.load(.acquire));
}

test "requesting separation keeps authored objects on the named six-channel speaker route" {
    const env = struct {
        extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;
    };
    const path = env.getenv("FA_OBJECT_MUSIC") orelse return error.SkipZigTest;
    const Model = struct {
        active: std.atomic.Value(bool) = .init(false),
        fn infer(ctx: ?*anyopaque, input: *const [separator.input_size]f32, _: *[separator.output_size]f32, _: bool) callconv(.c) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            for (input) |value| if (@abs(value) > 0.00001) {
                self.active.store(true, .release);
                break;
            };
            return false;
        }
        fn close(_: ?*anyopaque) callconv(.c) void {}
    };
    const engine = try Engine.createWithDeviceFactory(std.testing.allocator, .{
        .open = TestOutput.openWide,
        .automatic = TestOutput.automatic,
        .configured = TestOutput.configured,
    }, 0);
    defer engine.destroy();
    var probe: Model = .{};
    var enable: Request = .{ .kind = .separator, .separator_model = .{ .context = &probe, .infer = Model.infer, .close = Model.close } };
    try std.testing.expect(engine.submit(&enable));
    var first: Request = .{ .kind = .play_path, .path = std.mem.span(path) };
    try std.testing.expect(engine.submit(&first));
    var output: [512 * 6]f32 = undefined;
    var heard = false;
    const deadline = c.fa_monotonic_ns() + 10 * std.time.ns_per_s;
    while (c.fa_monotonic_ns() < deadline and !heard) {
        engine.renderDevice(&output);
        for (0..512) |i| {
            const frame = output[6 * i ..][0..6];
            for (frame) |sample| {
                try std.testing.expect(std.math.isFinite(sample));
                heard = heard or @abs(sample) > 0.00001;
            }
        }
        c.fa_sleep_ms(2);
    }
    try std.testing.expect(heard);
    try std.testing.expectEqual(SceneSignal.objects, engine.scene_signal.load(.monotonic));
    try std.testing.expectEqual(RenderRoute.scene_speakers, engine.render_route.load(.monotonic));
    var disable: Request = .{ .kind = .separator };
    try std.testing.expect(engine.submit(&disable));
    try std.testing.expect(!probe.active.load(.acquire));
}

test "explicit HRIR and external pose provider supersede the prewarmed desktop bank" {
    const a = std.testing.allocator;
    const engine = try Engine.createWithDeviceFactory(a, .{
        .open = TestOutput.open,
        .automatic = TestOutput.automatic,
        .configured = TestOutput.configured,
    }, 48000);
    defer engine.destroy();
    const automatic = engine.ensureDesktopHeadphoneFilter() orelse return error.ExpectedAutomaticHeadphoneBank;
    try std.testing.expectEqual(automatic, engine.selectedHeadphoneFilter().?);
    try std.testing.expect(automatic.bank.model == .measured_grid);
    // This scope uses the real control APIs and synthetic output hardware.
    try std.testing.expect(engine.head_pose.configure(.software_headphones, .external, null, null));
    var bytes: [60]u8 = @splat(0);
    @memcpy(bytes[0..8], "FAHRIR01");
    std.mem.writeInt(u32, bytes[8..12], 48000, .little);
    std.mem.writeInt(u32, bytes[12..16], 2, .little);
    std.mem.writeInt(u32, bytes[16..20], 1, .little);
    const measured = [_]f32{ 1, 0, 0, 0.75, 0.125, 0, 1, 0, 0.25, 0.5 };
    for (measured, 0..) |value, i|
        std.mem.writeInt(u32, bytes[20 + 4 * i ..][0..4], @bitCast(value), .little);
    try std.testing.expect(engine.setHeadphoneHrir(&bytes));
    const explicit = engine.selectedHeadphoneFilter() orelse return error.ExpectedCallerHrir;
    try std.testing.expect(explicit != automatic and explicit.bank.model == .measured);
    try std.testing.expectEqual([2]f32{ 0.75, 0.125 }, explicit.bank.impulse[0]);
    engine.desktop_spatial_gate.store(true, .release);
    try std.testing.expect(engine.softwareHeadphoneRouteActive());
    try std.testing.expectEqual(explicit, engine.preparedSceneHeadphone().?);
    {
        const scene = try engine.createPlaybackScene(.{
            .format = .{ .objects = .{ .maximum_objects = 1 } },
            .rate = 48000,
            .intent = .world_locked,
            .sizing = .{ .slots = 2, .frames = 128, .keys = 2 },
        });
        defer scene.destroy();
        try std.testing.expectEqual(@as(*const hrtf.Bank, &explicit.bank), scene.config.bank.?);
        try std.testing.expectEqual(@as(*const @import("spatial/head_pose.zig").HeadPoseProvider, &engine.head_pose.provider), scene.config.pose_provider.?);
        try std.testing.expect(scene.primary.headphones != null);
    }
    try std.testing.expect(!engine.setHeadphoneHrir(bytes[0..20]));
    try std.testing.expectEqual(explicit, engine.selectedHeadphoneFilter().?);
    try std.testing.expect(engine.head_pose.configure(.system_spatialized, .fixed, null, null));
    try std.testing.expect(!engine.softwareHeadphoneRouteActive());
    try std.testing.expectEqual(explicit, engine.selectedHeadphoneFilter().?);
    try std.testing.expect(engine.setHeadphoneHrir(null));
    try std.testing.expectEqual(automatic, engine.selectedHeadphoneFilter().?);
}

test "paired AutoMix ingress keeps authored object presentation even when the model requests neutral" {
    const a = std.testing.allocator;
    const engine = try Engine.createWithRate(a, true, 48000);
    defer engine.destroy();
    try std.testing.expect(engine.head_pose.configure(.software_headphones, .fixed, null, null));
    var bytes: [40]u8 = @splat(0);
    @memcpy(bytes[0..8], "FAHRIR01");
    std.mem.writeInt(u32, bytes[8..12], 48000, .little);
    std.mem.writeInt(u32, bytes[12..16], 1, .little);
    std.mem.writeInt(u32, bytes[16..20], 1, .little);
    for ([_]f32{ 1, 0, 0, 0.5, -0.25 }, 0..) |value, i|
        std.mem.writeInt(u32, bytes[20 + 4 * i ..][0..4], @bitCast(value), .little);
    try std.testing.expect(engine.setHeadphoneHrir(&bytes));

    for (0..2) |port| {
        const scene = try engine.createPlaybackScene(.{
            .format = .{ .objects = .{ .maximum_objects = 1 } },
            .rate = 48000,
            .intent = .world_locked,
            .sizing = .{ .slots = 2, .frames = 32, .keys = 2 },
        });
        defer scene.destroy();
        engine.neutral_inputs.set(port);
        defer engine.neutral_inputs.unset(port);
        try std.testing.expect(engine.wantsNeutral(port));
        const media: u64 = 123;
        try scene.primary.queue.tryPushTagged(scene.primary.lane.accepted_generation, .{
            .sample_rate = 48000,
            .first_media_frame = media,
            .frames = 4,
            .payload = .{ .objects = .{ .first_frame = media, .frames = 4, .planes = &.{.{
                .id = 7,
                .samples = &.{ 0.25, 0.25, 0.25, 0.25 },
                .keys = &.{.{ .frame = media, .position = .{ 1, 0, 0 } }},
            }} } },
        });
        const rendered = try engine.readEdge(scene, null, port);
        try std.testing.expectEqual(@as(usize, 8), rendered.len);
        for (0..4) |i| {
            try std.testing.expectApproxEqAbs(@as(f32, 0.125), rendered[2 * i], 0.000001);
            try std.testing.expectApproxEqAbs(@as(f32, -0.0625), rendered[2 * i + 1], 0.000001);
        }
    }
}

test "empty Program drains its ordinary HRIR history without advancing media time" {
    const engine = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer engine.destroy();
    try std.testing.expect(engine.head_pose.configure(.software_headphones, .fixed, null, null));
    var bytes: [48]u8 = @splat(0);
    @memcpy(bytes[0..8], "FAHRIR01");
    std.mem.writeInt(u32, bytes[8..12], 48000, .little);
    std.mem.writeInt(u32, bytes[12..16], 1, .little);
    std.mem.writeInt(u32, bytes[16..20], 2, .little);
    for ([_]f32{ 1, 0, 0, 0.5, -0.25, 0.125, 0.75 }, 0..) |value, i|
        std.mem.writeInt(u32, bytes[20 + 4 * i ..][0..4], @bitCast(value), .little);
    try std.testing.expect(engine.setHeadphoneHrir(&bytes));
    engine.setPaused(false);
    engine.render_paused = false;
    engine.ramp.set(1, 0);
    const dry: Frame = .{
        .pcm = .{ 0.25, 0 },
        .transition = .{},
        .media_us = 123456,
        .duration = 2000,
        .generation = 80,
        .index = 0,
        .transition_id = 0,
    };
    try std.testing.expectEqual(@as(usize, 1), engine.output.push(&.{dry}));
    var onset: [2]f32 = undefined;
    engine.renderDevice(&onset);
    try std.testing.expectApproxEqAbs(@as(f32, 0.125), onset[0], 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, -0.0625), onset[1], 0.000001);
    const previous = engine.presentationClock() orelse return error.ExpectedDryPresentation;
    try std.testing.expectEqual(@as(u64, 123456), previous.media_time_us);
    var drain: [8]f32 = undefined;
    engine.renderDevice(&drain);
    try std.testing.expectApproxEqAbs(@as(f32, 0.03125), drain[0], 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1875), drain[1], 0.000001);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0, 0, 0 }, drain[2..]);
    const after = engine.presentationClock() orelse return error.ExpectedHeldPresentation;
    try std.testing.expectEqual(previous.media_time_us, after.media_time_us);
    try std.testing.expectEqual(previous.generation, after.generation);
}

test "single authored Scene does not accept a non-unity ordinary stem control" {
    const a = std.testing.allocator;
    const engine = try Engine.createWithRate(a, true, 48000);
    defer engine.destroy();
    const scene = try engine.createPlaybackScene(.{
        .format = .{ .objects = .{ .maximum_objects = 1 } },
        .rate = 48000,
        .intent = .world_locked,
        .sizing = .{ .slots = 2, .frames = 32, .keys = 2 },
    });
    defer scene.destroy();
    try scene.primary.queue.tryPushTagged(scene.primary.lane.accepted_generation, .{
        .sample_rate = 48000,
        .first_media_frame = 103,
        .frames = 4,
        .payload = .{ .objects = .{ .first_frame = 103, .frames = 4, .planes = &.{.{
            .id = 6,
            .samples = &.{ 0.25, 0.25, 0.25, 0.25 },
            .keys = &.{.{ .frame = 103, .position = .{ 1, 0, 0 } }},
        }} } },
    });
    engine.audible_scene.store(scene, .release);
    defer engine.audible_scene.store(null, .release);
    var first: [2]f32 = undefined;
    engine.renderDevice(&first);
    try std.testing.expectEqual(SceneSignal.objects, engine.scene_signal.load(.monotonic));
    try std.testing.expectApproxEqAbs(@as(f32, 0.17677669), first[0], 0.000001);
    try std.testing.expectEqual(first[0], first[1]);
    try std.testing.expect(!engine.setStemGain(0, 0.5));
    try std.testing.expect(engine.setStemGain(0, 1));
    const before = engine.presentationClock() orelse return error.ExpectedScenePresentation;
    var second: [2]f32 = undefined;
    engine.renderDevice(&second);
    const after = engine.presentationClock() orelse return error.ExpectedRelativePresentation;
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(before.generation, after.generation);
    try std.testing.expect(after.media_time_us > before.media_time_us);
}
