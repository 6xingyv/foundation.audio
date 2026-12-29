const std = @import("std");
const control = @import("../engine_control.zig");
const decoder = @import("decoder.zig");
const Wake = @import("../wake.zig").Wake;
const Ring = @import("../ring.zig").Ring;
const Source = @import("../audio_source.zig").Source;
const Layout = @import("../graph/format.zig").Layout;
const Compiler = @import("../graph/compiler.zig").CompileContext;
const decoded = @import("../decode/block.zig");
const SceneQueue = @import("../decode/scene_queue.zig").SceneQueue;
const HeadphoneIntent = @import("../spatial/scene_session.zig").HeadphoneIntent;
const JocAsset = @import("../decode/eac3_joc/tables.zig").Asset;
const io = std.Io.Threaded.global_single_threaded.io();

// Includes active native workers and their synchronous foreign callbacks.
// JNI owners transfer Java close to their independently bounded, pre-attached
// cleanup lane after decoder join; that lane retains all Java resources until
// close completes without retaining this worker's memory or admission permit.
const retained_limit = 8;
var retained_count: std.atomic.Value(u32) = .init(0);

pub const RetirementPermit = struct {
    pub fn acquire() !RetirementPermit {
        var count = retained_count.load(.monotonic);
        while (count < retained_limit) {
            count = retained_count.cmpxchgWeak(count, count + 1, .acq_rel, .monotonic) orelse return .{};
        }
        return error.SourceRetirementLimit;
    }

    pub fn release(_: RetirementPermit) void {
        _ = retained_count.fetchSub(1, .release);
    }
};

/// Progressive demux may block waiting for a complete packet. Isolate it from
/// engine commands so pause/settings/metadata/seek handover remain responsive.
pub const Worker = struct {
    allocator: std.mem.Allocator,
    source: ?decoder.Decoder = null,
    remote: ?Remote = null,
    rate: std.atomic.Value(u32) = .init(0),
    source_access: std.atomic.Value(SourceAccess) = .init(.unknown),
    ios_seek_position: @import("../atomic.zig").U64 = .init(0), // encoded position + 1
    ios_seek_requested_ms: @import("../atomic.zig").U64 = .init(0),
    ios_seek_proof_rate: std.atomic.Value(u32) = .init(0),
    direct_wide_stereo: std.atomic.Value(bool) = .init(false),
    // Absolute PCM sample index, published before the corresponding ring write.
    // Once a source stops being provably direct FL/FR, no later PCM is credited
    // to the prefix. The consumer can still recover previously verified frames.
    verified_stereo_prefix: std.atomic.Value(usize) = .init(0),
    duration_ms: u64 = 0,
    track_gain_db: ?f32 = null,
    album_gain_db: ?f32 = null,
    track: @import("../transition/automix.zig").Track = .{},
    metadata: []u8 = &.{},
    pcm: Ring(f32),
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    // Only non-realtime producer/control code takes this gate. Never hold
    // it through FFmpeg, foreign callbacks, parking, or destruction.
    publish_gate: std.Io.Mutex = .init,
    data_ready: ?*Wake,
    space_ready: Wake,
    thread: ?std.Thread = null,
    retirement: ?Retirement = null,
    owned_joc: ?*JocAsset = null,
    // Producer -> engine, immutable after the release-store to rate.
    candidate: ?SceneCandidate = null,
    // Engine -> producer. The publish gate owns both borrowed pointers.
    destination: ?Destination = null,
    decided: std.atomic.Value(bool) = .init(false),

    pub const SourceAccess = enum(u8) { unknown, range, sequential, local_reopen };

    const Retirement = struct {
        const Phase = enum(u8) { active, retire, construction_failed };
        ready: Wake,
        permit: RetirementPermit,
        phase: std.atomic.Value(Phase) = .init(.active),
        // The control owner drops its reference only after its final notify.
        // The reaper holds the other until decoder join and the source close
        // ownership transfer have completed.
        owners: std.atomic.Value(u8) = .init(2),
    };

    const Remote = struct {
        source: Source,
        seekable: bool,
        ios_local_source: bool = false,
        rate: u32,
        seek_ms: u64,
        layout: ?Layout = null,
        spatial: bool = false,
        joc_asset: ?*const JocAsset = null,
    };
    pub const SceneCandidate = struct {
        format: decoded.Format,
        rate: u32,
        intent: HeadphoneIntent,
        sizing: @import("../spatial/scene_session.zig").Sizing = .{},
        // Authored IAMF stereo is not the conventional FFmpeg PCM route.
        ordinary_pcm: bool = false,
    };
    const Destination = struct {
        queue: *SceneQueue,
        generation: u64,
        finished: *std.atomic.Value(bool),
    };

    pub fn create(allocator: std.mem.Allocator, source: decoder.Decoder, data_ready: *Wake) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);
        var space_ready = try Wake.init();
        errdefer space_ready.deinit();
        self.* = .{ .allocator = allocator, .source = source, .data_ready = data_ready, .space_ready = space_ready, .pcm = try Ring(f32).init(allocator, 32768) };
        errdefer self.pcm.deinit(allocator);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    pub fn open(allocator: std.mem.Allocator, source: Source, seekable: bool, rate: u32, seek_ms: u64, data_ready: *Wake) !*Worker {
        return openBuffered(allocator, source, seekable, rate, seek_ms, 32768, data_ready);
    }
    pub fn openBuffered(allocator: std.mem.Allocator, source: Source, seekable: bool, rate: u32, seek_ms: u64, capacity: usize, data_ready: *Wake) !*Worker {
        return openBufferedLayout(allocator, source, seekable, rate, seek_ms, null, capacity, data_ready);
    }
    pub fn openBufferedLayout(allocator: std.mem.Allocator, source: Source, seekable: bool, rate: u32, seek_ms: u64, layout: ?Layout, capacity: usize, data_ready: *Wake) !*Worker {
        return openRemote(allocator, .{ .source = source, .seekable = seekable, .rate = rate, .seek_ms = seek_ms, .layout = layout }, capacity, data_ready);
    }

    /// An offered native scene waits for exactly one beginScene() decision.
    /// All other open entry points remain PCM-only and never wait for one.
    /// The optional verified JOC asset is borrowed until deinit joins the worker.
    pub fn openSpatial(allocator: std.mem.Allocator, source: Source, seekable: bool, rate: u32, seek_ms: u64, layout: ?Layout, capacity: usize, data_ready: *Wake, joc_asset: ?*const JocAsset) !*Worker {
        return openRemote(allocator, .{
            .source = source,
            .seekable = seekable,
            .rate = rate,
            .seek_ms = seek_ms,
            .layout = layout,
            .spatial = true,
            .joc_asset = joc_asset,
        }, capacity, data_ready);
    }

    fn openRemote(allocator: std.mem.Allocator, remote: Remote, capacity: usize, data_ready: *Wake) !*Worker {
        return constructRemote(allocator, remote, capacity, data_ready, null);
    }

    /// Transfers the permit and Source only on success. The caller releases
    /// the permit on error. This worker cannot borrow the Engine allocator.
    pub fn openSpatialRetained(permit: RetirementPermit, source: Source, seekable: bool, rate: u32, seek_ms: u64, layout: ?Layout, capacity: usize, data_ready: *Wake, joc_asset: ?*const JocAsset, ios_local: bool) !*Worker {
        return constructRemote(std.heap.c_allocator, .{
            .source = source,
            .seekable = seekable,
            .ios_local_source = ios_local,
            .rate = rate,
            .seek_ms = seek_ms,
            .layout = layout,
            .spatial = true,
            .joc_asset = joc_asset,
        }, capacity, data_ready, permit);
    }

    fn constructRemote(allocator: std.mem.Allocator, remote: Remote, capacity: usize, data_ready: *Wake, permit: ?RetirementPermit) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);
        var space_ready = try Wake.init();
        errdefer space_ready.deinit();
        self.* = .{
            .allocator = allocator,
            .remote = remote,
            .pcm = try Ring(f32).init(allocator, capacity),
            .data_ready = data_ready,
            .space_ready = space_ready,
        };
        errdefer self.pcm.deinit(allocator);
        if (permit) |ticket| {
            // Asset contains only inline arrays. A retired decoder can
            // outlive a replaced/destroyed Engine and must borrow its copy.
            if (remote.joc_asset) |asset| {
                const copy = try allocator.create(JocAsset);
                copy.* = asset.*;
                self.owned_joc = copy;
                self.remote.?.joc_asset = copy;
            }
            errdefer if (self.owned_joc) |copy| allocator.destroy(copy);
            self.retirement = .{ .ready = try Wake.init(), .permit = ticket };
            const cleanup = &self.retirement.?;
            errdefer cleanup.ready.deinit();
            const reaper = try std.Thread.spawn(.{}, reap, .{self});
            self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
                cleanup.phase.store(.construction_failed, .release);
                cleanup.ready.notify();
                // No decoder started; close remains the caller's duty.
                reaper.join();
                return err;
            };
            // Only the ownership-bearing reaper relinquishes its OS handle.
            // It will join the actual decoder and run close before freeing.
            reaper.detach();
        } else {
            self.thread = try std.Thread.spawn(.{}, run, .{self});
        }
        return self;
    }

    /// Probe only on the thread owning the decoder. The first access unit
    /// remains available to either route if the renderer declines this offer.
    pub fn probeScene(source: *decoder.Decoder, rate: u32, joc_asset: ?*const JocAsset) ?SceneCandidate {
        _ = rate; // The per-track presentation bridge now admits native rates.
        if (source.scene_pcm_cursor != null) {
            const layout = source.output_layout.?;
            return .{ .format = Compiler.classify(.{ .pcm = layout }), .rate = source.rate, .intent = .world_locked, .ordinary_pcm = layout.ordinaryPcm() };
        }
        if (source.iamf == null) {
            if (joc_asset) |asset| source.enableJoc(asset) catch {};
            if (source.nativeSampleRate() == null) _ = source.probeTrueHd() catch null;
        }
        const native_rate = source.nativeSampleRate() orelse {
            // Probe the source layout independently of the requested output endpoint.
            const pcm = source.namedPcm() orelse return null;
            source.prepareNamedPcm(pcm) catch return null;
            return .{ .format = Compiler.classify(.{ .pcm = pcm.layout }), .rate = pcm.rate, .intent = .world_locked, .ordinary_pcm = pcm.layout.ordinaryPcm() };
        };
        const intent: HeadphoneIntent = if (source.iamfHeadphonesMode()) |mode| switch (mode) {
            .stereo => .direct_stereo,
            .head_locked => .head_locked,
            .binaural => .world_locked,
        } else .world_locked;
        return .{
            .format = Compiler.classify(source.spatialFormat() orelse return null),
            .rate = native_rate,
            .intent = intent,
            .sizing = if (@hasDecl(decoder.Decoder, "isTrueHd") and source.isTrueHd()) @import("../spatial/scene_session.zig").Sizing.truehd else .{},
        };
    }

    pub fn acceptScene(source: *decoder.Decoder, candidate: SceneCandidate) !void {
        if (source.nativeSampleRate() != null or source.scene_pcm_cursor != null) return;
        const layout = switch (candidate.format) {
            .pcm, .channel_bed => |ordered| ordered,
            else => return,
        };
        source.beginNamedPcm(.{ .layout = layout, .rate = candidate.rate });
    }

    pub fn sceneCandidate(self: *const Worker) ?SceneCandidate {
        if (self.rate.load(.acquire) == 0) return null;
        return self.candidate;
    }

    /// Engine thread only. Passing null selects compatibility PCM. The
    /// destination and its flag remain borrowed until deinit: v1 joins;
    /// retained workers sever the borrow under the publication gate.
    pub fn beginScene(self: *Worker, queue: ?*SceneQueue, generation: u64, finished: ?*std.atomic.Value(bool)) void {
        if (self.sceneCandidate() == null or self.decided.load(.acquire)) return;
        self.publish_gate.lockUncancelable(io);
        if (queue) |q| self.destination = .{ .queue = q, .generation = generation, .finished = finished.? };
        self.decided.store(true, .release);
        self.publish_gate.unlock(io);
        self.space_ready.notify();
    }

    /// The decoder publishes this once before the release-store to rate.
    /// Keep allocator provenance explicit when crossing Engine ownership.
    pub fn takeMetadata(self: *Worker, allocator: std.mem.Allocator) ![]u8 {
        if (self.metadata.len == 0) return &.{};
        const bytes = if (self.retirement != null)
            try allocator.dupe(u8, self.metadata)
        else
            self.metadata;
        if (self.retirement != null) self.allocator.free(self.metadata);
        self.metadata = &.{};
        return bytes;
    }

    pub fn deinit(self: *Worker) void {
        self.cancelled.store(true, .release);
        self.space_ready.notify();
        if (self.retirement) |*cleanup| {
            // No foreign calls or waits are allowed while borrowing Engine
            // storage. A blocked read holds neither pointer across this gate.
            self.publish_gate.lockUncancelable(io);
            if (self.destination) |destination| destination.finished.store(true, .release);
            self.destination = null;
            self.data_ready = null;
            self.publish_gate.unlock(io);
            cleanup.phase.store(.retire, .release);
            cleanup.ready.notify();
            self.dropRetirementRef(); // Last access by the Engine.
            return;
        }

        // Retain the original synchronous ownership contract for v1 callers.
        self.cancelSource();
        const c = decoder.c;
        const started = c.fa_monotonic_ns();
        const ready = self.data_ready.?;
        while (true) {
            const ticket = ready.ticket();
            if (self.done.load(.acquire)) break;
            const elapsed = c.fa_monotonic_ns() -| started;
            if (elapsed >= 2 * std.time.ns_per_s) {
                std.log.err("audio source did not return after cancellation; preserving its resources until it exits", .{});
                break;
            }
            ready.waitFor(ticket, 2 * std.time.ns_per_s - elapsed);
        }
        self.finish();
        self.destroyStorage();
    }

    fn reap(self: *Worker) void {
        const cleanup = &self.retirement.?;
        while (true) {
            const ticket = cleanup.ready.ticket();
            switch (cleanup.phase.load(.acquire)) {
                .active => cleanup.ready.wait(ticket),
                .construction_failed => return,
                .retire => break,
            }
        }
        {
            control.enterWorker();
            defer control.leaveWorker();
            self.cancelSource();
            self.finish();
        }
        self.dropRetirementRef();
    }

    fn dropRetirementRef(self: *Worker) void {
        const cleanup = &self.retirement.?;
        if (cleanup.owners.fetchSub(1, .acq_rel) == 1) self.destroyStorage();
    }

    fn cancelSource(self: *Worker) void {
        if (self.remote) |remote| {
            control.enterCallback();
            defer control.leaveCallback();
            remote.source.cancel.?(remote.source.context);
        }
    }

    fn finish(self: *Worker) void {
        self.thread.?.join();
        if (self.source) |*source| source.deinit();
        if (self.remote) |remote| {
            control.enterCallback();
            defer control.leaveCallback();
            remote.source.close.?(remote.source.context);
        }
    }

    fn destroyStorage(self: *Worker) void {
        const allocator = self.allocator;
        const permit = if (self.retirement) |*cleanup| token: {
            cleanup.ready.deinit();
            break :token @as(?RetirementPermit, cleanup.permit);
        } else null;
        self.space_ready.deinit();
        if (self.owned_joc) |asset| allocator.destroy(asset);
        allocator.free(self.metadata);
        self.pcm.deinit(allocator);
        allocator.destroy(self);
        if (permit) |token| token.release();
    }

    fn notifyIfBound(self: *Worker) void {
        self.publish_gate.lockUncancelable(io);
        defer self.publish_gate.unlock(io);
        if (self.data_ready) |ready| ready.notify();
    }

    extern fn fa_ios_log_worker_stage(stage: c_int, reason: [*:0]const u8) callconv(.c) void;

    fn run(self: *Worker) void {
        control.enterWorker();
        defer control.leaveWorker();
        defer {
            self.publish_gate.lockUncancelable(io);
            defer self.publish_gate.unlock(io);
            if (self.destination) |destination| destination.finished.store(true, .release);
            self.done.store(true, .release);
            if (self.data_ready) |ready| ready.notify();
        }
        self.decode() catch |err| {
            if (@import("builtin").os.tag == .ios and !self.cancelled.load(.acquire))
                fa_ios_log_worker_stage(1, @errorName(err).ptr);
            self.failed.store(true, .release);
        };
    }
    fn isCancelled(self: *Worker) bool {
        return self.cancelled.load(.acquire);
    }
    fn sceneBound(self: *Worker) bool {
        self.publish_gate.lockUncancelable(io);
        defer self.publish_gate.unlock(io);
        return self.destination != null;
    }

    fn sceneCanPush(self: *Worker) bool {
        self.publish_gate.lockUncancelable(io);
        defer self.publish_gate.unlock(io);
        return if (self.destination) |destination| destination.queue.canPush() else false;
    }

    pub fn iosSeekEvidence(self: *const Worker) ?decoder.Decoder.IosSeekEvidence {
        if (@import("builtin").os.tag != .ios) return null;
        const encoded = self.ios_seek_position.load(.acquire);
        if (encoded == 0) return null;
        return .{
            .requested_ms = self.ios_seek_requested_ms.load(.monotonic),
            .position_us = encoded - 1,
            .rate = self.ios_seek_proof_rate.load(.monotonic),
        };
    }

    fn publishIosSeekEvidence(self: *Worker) void {
        if (@import("builtin").os.tag != .ios or self.ios_seek_position.load(.monotonic) != 0) return;
        const evidence = self.source.?.ios_seek_evidence orelse return;
        if (evidence.position_us == std.math.maxInt(u64)) return;
        self.ios_seek_requested_ms.store(evidence.requested_ms, .monotonic);
        self.ios_seek_proof_rate.store(evidence.rate, .monotonic);
        self.ios_seek_position.store(evidence.position_us + 1, .release);
    }

    fn publishScene(self: *Worker, block: decoded.Block) !bool {
        self.publish_gate.lockUncancelable(io);
        defer self.publish_gate.unlock(io);
        if (self.isCancelled()) return false;
        const destination = self.destination orelse return false;
        try destination.queue.tryPushTagged(destination.generation, block);
        self.publishIosSeekEvidence();
        if (self.data_ready) |ready| ready.notify();
        return true;
    }

    fn decodeScene(self: *Worker) !void {
        while (true) {
            const ticket = self.space_ready.ticket();
            if (self.isCancelled()) return;
            if (!self.sceneCanPush()) {
                self.space_ready.wait(ticket);
                continue;
            }
            const block = try self.source.?.readBlock() orelse return;
            if (!try self.publishScene(block)) return;
        }
    }
    fn decode(self: *Worker) !void {
        if (self.remote) |remote| {
            const seekable = remote.seekable and blk: {
                control.enterCallback();
                defer control.leaveCallback();
                break :blk remote.source.get_size.?(remote.source.context) >= 0;
            };
            if (self.isCancelled()) return;
            self.source = try decoder.Decoder.openSourceLayout(self.allocator, remote.source, seekable, remote.rate, remote.layout);
            if (self.isCancelled()) return;
            const source = &self.source.?;
            // Non-seekable PCM supports sample discard. Do not offer native
            // blocks unless their decoder can also preroll the metadata.
            if (remote.spatial and (remote.seek_ms == 0 or seekable))
                self.candidate = probeScene(source, source.rate, remote.joc_asset);
            if (remote.seek_ms > 0 and self.candidate == null) {
                if (seekable) try self.source.?.seek(remote.seek_ms) else {
                    source.skip_frames = try std.math.mul(u64, remote.seek_ms, source.rate) / 1000;
                }
            }
            self.duration_ms = source.duration_ms;
            self.track_gain_db = source.replayGain("replaygain_track_gain");
            self.album_gain_db = source.replayGain("replaygain_album_gain");
            self.track = @import("../transition/automix.zig").Track.read(source);
            self.metadata = @import("../metadata.zig").wire(self.allocator, source) catch &.{};
            self.direct_wide_stereo.store(source.directWideStereo() and self.candidate == null, .release);
            if (@import("builtin").os.tag == .ios)
                self.source_access.store(if (remote.ios_local_source) .local_reopen else if (seekable) .range else .sequential, .release);
            self.rate.store(source.rate, .release);
            self.notifyIfBound();
            if (self.candidate != null) {
                while (true) {
                    const ticket = self.space_ready.ticket();
                    if (self.isCancelled()) return;
                    if (self.decided.load(.acquire)) break;
                    self.space_ready.wait(ticket);
                }
                if (self.isCancelled()) return;
                const native_scene = self.sceneBound();
                if (!native_scene) source.declineJoc() else try acceptScene(source, self.candidate.?);
                if (remote.seek_ms > 0) try source.seek(remote.seek_ms);
                if (native_scene) return self.decodeScene();
            }
        }
        var stereo_prefix = true;
        while (!self.isCancelled()) {
            const samples = try self.source.?.read();
            if (samples.len == 0) return;
            // Publish source eligibility before any PCM generated by read().
            // If the decoder exposes a different native layout, fail closed.
            stereo_prefix = stereo_prefix and self.source.?.directWideStereo();
            self.direct_wide_stereo.store(stereo_prefix, .release);
            var offset: usize = 0;
            while (offset < samples.len) {
                const ticket = self.space_ready.ticket();
                if (self.isCancelled()) return;
                const channels = self.source.?.channels;
                const free = @min(self.pcm.data.len - self.pcm.available(), samples.len - offset);
                const count = free - free % channels;
                if (stereo_prefix and count != 0) {
                    // In this SPSC ring a concurrent read can only increase
                    // free space, so push writes at least this complete batch.
                    self.verified_stereo_prefix.store(self.pcm.write.load(.monotonic) +% count, .release);
                }
                const written = self.pcm.push(samples[offset..][0..count]);
                if (written == 0) {
                    self.space_ready.wait(ticket);
                } else {
                    offset += written;
                    self.publishIosSeekEvidence();
                    self.notifyIfBound();
                }
            }
        }
    }
};

test {
    _ = @import("stream_decoder_test.zig");
}
