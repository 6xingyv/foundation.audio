const std = @import("std");
const control = @import("../engine_control.zig");
const graph = @import("graph.zig");
const Ring = @import("../ring.zig").Ring;
const Wake = @import("../wake.zig").Wake;
const Stereo = graph.Stereo;
const ios = @import("builtin").os.tag == .ios;
const sparse_mobile_inference = @import("builtin").abi == .android or ios;

pub const stems = 4;
pub const StemFrame = [stems]Stereo;
const Input = struct {
    frame: u64,
    epoch: u64,
    sample: Stereo,
    zero_prefix: u32 = 0,
    reset: bool,
};
const Output = struct { frame: u64, epoch: u64, samples: StemFrame };
const Dry = struct { sample: Stereo, epoch: u64, inferred: bool };

pub const Stats = extern struct {
    graph_latency_frames: u32,
    input_dropped_frames: u32,
    output_dropped_frames: u32,
    inference_failures: u32,
    fallback_frames: u32,
    expired_frames: u32,
    input_waiting_frames: u32,
    output_waiting_frames: u32,
    last_inference_us: u32,
};

pub const Kernel = struct {
    context: *anyopaque,
    process: *const fn (*anyopaque, []const Stereo, []StemFrame, bool) bool,
    close: *const fn (*anyopaque) void,
    chunk_frames: usize,
    lookbehind_frames: usize = 0,
};

/// The render side submits graph-frame stamps. The worker only ever publishes
/// results for those stamps, so late blocks cannot move the audio clock.
pub const Async = struct {
    allocator: std.mem.Allocator,
    kernel: Kernel,
    latency: usize,
    input: Ring(Input),
    output: Ring(Output),
    dry: []Dry,
    work_input: []Stereo,
    work_output: []StemFrame,
    work_packets: []Output,
    epoch: u64 = 0,
    next_frame: ?u64 = null,
    track_marker: ?f32 = null,
    input_dropped: std.atomic.Value(u32) = .init(0),
    output_dropped: std.atomic.Value(u32) = .init(0),
    inference_failures: std.atomic.Value(u32) = .init(0),
    fallback: std.atomic.Value(u32) = .init(0),
    expired: std.atomic.Value(u32) = .init(0),
    last_inference_us: std.atomic.Value(u32) = .init(0),
    worker: std.Thread,
    input_ready: Wake,
    // Render-owned count of successfully queued packets since the last wake.
    pending_wake_frames: usize = 0,
    // On the Android/iOS Program graph, keep the exact original chunk phase
    // even while the worker is parked for an entirely inactive lane.
    inference_tail: usize = 0,
    chunk_origin: u64 = 0,
    last_submitted: ?u64 = null,
    running: std.atomic.Value(bool) = .init(true),
    reset_floor: u64 = 0,
    refs: usize = 1,
    voice_target: ?*const std.atomic.Value(u32) = null,
    lookahead_enabled: ?*const std.atomic.Value(bool) = null,

    pub fn create(a: std.mem.Allocator, kernel: Kernel, latency: usize, queue_capacity: usize) !*Async {
        const minimum = std.math.add(usize, kernel.chunk_frames, kernel.lookbehind_frames) catch return error.InvalidAsyncLatency;
        if (kernel.chunk_frames == 0 or latency < minimum or queue_capacity <= latency)
            return error.InvalidAsyncLatency;
        return createInternal(a, kernel, latency, queue_capacity, null, null);
    }

    /// Same model/queue worker as stereo, fed by already-buffered decoder PCM.
    /// Its consumer mixes only matched indices; it has no delay/dry ring.
    pub fn createLookahead(a: std.mem.Allocator, kernel: Kernel, target: *const std.atomic.Value(u32), enabled: *const std.atomic.Value(bool)) !*Async {
        const capacity = 32768;
        const minimum = std.math.add(usize, kernel.chunk_frames, kernel.lookbehind_frames) catch return error.InvalidAsyncLatency;
        if (kernel.chunk_frames == 0 or minimum > capacity) return error.InvalidAsyncLatency;
        return createInternal(a, kernel, 0, capacity, target, enabled);
    }

    fn createInternal(a: std.mem.Allocator, kernel: Kernel, latency: usize, queue_capacity: usize, target: ?*const std.atomic.Value(u32), enabled: ?*const std.atomic.Value(bool)) !*Async {
        const self = try a.create(Async);
        errdefer a.destroy(self);
        var input_ready = try Wake.init();
        errdefer input_ready.deinit();
        var input = try Ring(Input).init(a, queue_capacity);
        errdefer input.deinit(a);
        var output = try Ring(Output).init(a, queue_capacity);
        errdefer output.deinit(a);
        const dry = try a.alloc(Dry, latency);
        errdefer a.free(dry);
        const work_input = try a.alloc(Stereo, kernel.chunk_frames);
        errdefer a.free(work_input);
        const work_output = try a.alloc(StemFrame, kernel.chunk_frames);
        errdefer a.free(work_output);
        const work_packets = try a.alloc(Output, kernel.chunk_frames);
        errdefer a.free(work_packets);
        self.* = .{
            .allocator = a,
            .kernel = kernel,
            .latency = latency,
            .input = input,
            .output = output,
            .dry = dry,
            .work_input = work_input,
            .work_output = work_output,
            .work_packets = work_packets,
            .worker = undefined,
            .input_ready = input_ready,
            .voice_target = target,
            .lookahead_enabled = enabled,
        };
        self.worker = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn retain(self: *Async) void {
        self.refs += 1;
    }

    pub fn release(self: *Async) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.running.store(false, .release);
        self.input_ready.notify();
        self.worker.join();
        self.input_ready.deinit();
        {
            control.enterCallback();
            defer control.leaveCallback();
            self.kernel.close(self.kernel.context);
        }
        const a = self.allocator;
        self.input.deinit(a);
        self.output.deinit(a);
        a.free(self.dry);
        a.free(self.work_input);
        a.free(self.work_output);
        a.free(self.work_packets);
        a.destroy(self);
    }

    pub fn releaseContext(context: *anyopaque) void {
        const self: *Async = @ptrCast(@alignCast(context));
        self.release();
    }

    fn run(self: *Async) void {
        control.enterWorker();
        defer control.leaveWorker();
        var first: u64 = 0;
        var count: usize = 0;
        var reset = true;
        var segment_start: u64 = 0;
        var epoch: ?u64 = null;
        while (true) {
            const ticket = self.input_ready.ticket();
            if (!self.running.load(.acquire)) return;
            var batch: [graph.block_frames]Input = undefined;
            const n = self.input.pop(&batch);
            if (n == 0) {
                self.input_ready.wait(ticket);
                continue;
            }
            for (batch[0..n]) |packet| {
                if (packet.reset or epoch != packet.epoch or packet.frame != first +% count) {
                    epoch = packet.epoch;
                    count = packet.zero_prefix;
                    first = packet.frame -% count;
                    if (count != 0) @memset(self.work_input[0..count], .{ 0, 0 });
                    reset = true;
                    segment_start = first;
                }
                self.work_input[count] = packet.sample;
                count += 1;
                if (count != self.work_input.len) continue;
                const silent = for (self.work_input) |sample| {
                    if (sample[0] != 0 or sample[1] != 0) break false;
                } else true;
                const infer = !silent and self.lookaheadActive();
                const io = std.Io.Threaded.global_single_threaded.io();
                const started = if (infer) std.Io.Timestamp.now(io, .awake) else undefined;
                const inferred = infer and blk: {
                    control.enterCallback();
                    defer control.leaveCallback();
                    break :blk self.kernel.process(self.kernel.context, self.work_input, self.work_output, reset);
                };
                if (infer) {
                    const elapsed_ns = started.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
                    self.last_inference_us.store(@intCast(std.math.clamp(@divTrunc(elapsed_ns, 1000), 0, std.math.maxInt(u32))), .monotonic);
                    if (!inferred) addCount(&self.inference_failures, 1);
                }
                const success = inferred and self.lookaheadActive();
                if (success) {
                    var packets: usize = 0;
                    for (self.work_output, 0..) |*samples, i| {
                        const stamp = first +% i;
                        if (stamp -% segment_start < self.kernel.lookbehind_frames) continue;
                        self.work_packets[packets] = .{
                            .frame = stamp -% self.kernel.lookbehind_frames,
                            .epoch = epoch.?,
                            .samples = if (self.lookahead_enabled != null) .{ samples[0], .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } } else samples.*,
                        };
                        packets += 1;
                    }
                    addCount(&self.output_dropped, packets - self.output.push(self.work_packets[0..packets]));
                } else {
                    segment_start = first +% count;
                }
                reset = !success;
                first +%= count;
                count = 0;
            }
        }
    }

    fn lookaheadActive(self: *const Async) bool {
        const enabled = self.lookahead_enabled orelse return true;
        return enabled.load(.acquire) and self.voice_target.?.load(.acquire) != @as(u32, @bitCast(@as(f32, 1)));
    }

    fn addCount(counter: *std.atomic.Value(u32), count: usize) void {
        if (count != 0) _ = counter.fetchAdd(@intCast(@min(count, std.math.maxInt(u32))), .monotonic);
    }

    pub fn stats(self: *const Async) Stats {
        return .{
            .graph_latency_frames = @intCast(@min(self.latency, std.math.maxInt(u32))),
            .input_dropped_frames = self.input_dropped.load(.monotonic),
            .output_dropped_frames = self.output_dropped.load(.monotonic),
            .inference_failures = self.inference_failures.load(.monotonic),
            .fallback_frames = self.fallback.load(.monotonic),
            .expired_frames = self.expired.load(.monotonic),
            .input_waiting_frames = @intCast(@min(self.input.available(), std.math.maxInt(u32))),
            .output_waiting_frames = @intCast(@min(self.output.available(), std.math.maxInt(u32))),
            .last_inference_us = self.last_inference_us.load(.monotonic),
        };
    }

    pub const LookaheadInput = Input;
    pub fn submitLookahead(self: *Async, input: []const LookaheadInput) void {
        if (!self.lookaheadActive()) return;
        const written = self.input.push(input);
        addCount(&self.input_dropped, input.len - written);
        if (written != 0) self.input_ready.notify();
    }

    /// Exact queue-frame match; O(log n) to discard expired records. No
    /// waiting for a worker, no synthetic replacement dry sample.
    pub fn takeVocal(self: *Async, frame: u64, epoch: u64) ?Stereo {
        const active = self.lookaheadActive();
        const q = self.output.beginRead(self.output.data.len);
        var i: usize = 0;
        if (q.len() != 0 and q.at(0).frame < frame) {
            var end = q.len();
            while (i < end) {
                const mid = i + (end - i) / 2;
                if (q.at(mid).frame < frame) i = mid + 1 else end = mid;
            }
        }
        var voice: ?Stereo = null;
        var consumed = i;
        if (i < q.len() and q.at(i).frame == frame) {
            const item = q.at(i);
            if (active and item.epoch == epoch) voice = item.samples[0];
            consumed += 1;
        }
        addCount(&self.expired, consumed - @intFromBool(voice != null));
        addCount(&self.fallback, @intFromBool(active and voice == null));
        if (consumed != 0) _ = self.output.discard(consumed);
        return voice;
    }

    pub fn process(self: *Async, b: graph.Block) void {
        var offset: usize = 0;
        while (offset < b.frames) {
            const count: usize = @min(b.frames - offset, graph.block_frames);
            self.processPart(b, offset, count);
            offset += count;
        }
    }

    fn processPart(self: *Async, b: graph.Block, offset: usize, count: usize) void {
        const first = b.first_frame +% offset;
        const reset = (b.discontinuity and offset == 0) or self.next_frame != first;
        if (reset) {
            self.epoch +%= 1;
            self.reset_floor = first;
            self.pending_wake_frames = 0;
            self.inference_tail = 0;
            self.chunk_origin = first;
            self.last_submitted = null;
            self.track_marker = null;
        }
        self.next_frame = first +% count;
        var input: [graph.block_frames]Input = undefined;
        const singing = if (self.voice_target) |gain| gain.load(.acquire) != @as(u32, @bitCast(@as(f32, 1))) else false;
        const original = b.inputs[0][offset..][0..count];
        var inference: [graph.block_frames]bool = undefined;
        const sparse = sparse_mobile_inference and b.inputs.len >= 3;
        var queued: [graph.block_frames]Input = undefined;
        var queued_count: usize = 0;
        for (original, input[0..count], inference[0..count], offset..) |sample, *packet, *active, i| {
            // The application graph supplies a level (not an impulse), so a
            // control-rate converter cannot lose a short track marker on SRC.
            if (b.inputs.len >= 3) {
                const marker = b.inputs[2][i][0];
                if (self.track_marker != null and self.track_marker != marker) {
                    self.epoch +%= 1;
                    self.inference_tail = 0;
                    self.chunk_origin = b.first_frame +% i;
                    self.last_submitted = null;
                }
                self.track_marker = marker;
            }
            const eligible = (b.inputs.len < 4 or b.inputs[3][i][0] > 0.5) and
                // Only the incoming AutoMix lane has an overlap control.
                (b.inputs.len < 5 or b.inputs[4][i][0] >= 0);
            active.* = eligible and (singing or b.inputs.len == 1 or b.outputs.len == stems or b.inputs[1][i][1] > 1.5);
            packet.* = .{ .frame = b.first_frame +% i, .epoch = self.epoch, .sample = if (active.*) sample else .{ 0, 0 }, .reset = reset and i == offset };
            if (!sparse or (ios and !active.* and self.inference_tail == 0)) continue;
            const phase: usize = @intCast((packet.frame -% self.chunk_origin) % self.kernel.chunk_frames);
            if (active.*) {
                // Finish the chunk containing this frame and pass one full
                // all-zero chunk through the existing silent/reset branch.
                // This preserves the trailing output and recurrent state.
                self.inference_tail = self.kernel.chunk_frames - 1 - phase + self.kernel.chunk_frames;
            }
            if (active.* or self.inference_tail != 0) {
                // A missing span contained nothing but zeros. Recreate
                // just its final partial prefix to retain epoch chunk phase.
                queued[queued_count] = packet.*;
                if (self.last_submitted != packet.frame -% 1)
                    queued[queued_count].zero_prefix = @intCast(phase);
                queued_count += 1;
                self.last_submitted = packet.frame;
                if (!active.*) self.inference_tail -= 1;
            }
        }
        const submitted = if (sparse) queued[0..queued_count] else input[0..count];
        const written = if (submitted.len != 0) self.input.push(submitted) else 0;
        addCount(&self.input_dropped, submitted.len - written);
        self.pending_wake_frames += written;
        if (sparse) for (submitted[0..written]) |packet| {
            self.pending_wake_frames += packet.zero_prefix;
        };
        if (self.pending_wake_frames >= self.kernel.chunk_frames) {
            self.pending_wake_frames %= self.kernel.chunk_frames;
            self.input_ready.notify();
        }
        // One acquire and one release per graph block. Expired packets spend a
        // shared budget, not a fresh graph.block_frames budget for every sample.
        const q = self.output.beginRead(self.output.data.len);
        var consumed: usize = 0;
        var expired: usize = 0;
        var dry_frames: usize = 0;
        for (input[0..count], original, inference[0..count], offset..) |packet, raw, active, i| {
            const slot: usize = @intCast(packet.frame % self.latency);
            var samples: StemFrame = @splat(.{ 0, 0 });
            var valid: f32 = 0;
            if (packet.frame -% self.reset_floor >= self.latency) {
                const original_frame = self.dry[slot];
                samples[3] = original_frame.sample;
                const wanted = original_frame.epoch;
                const desired = packet.frame -% self.latency;
                while (consumed < q.len() and expired < graph.block_frames) {
                    const item = q.at(consumed);
                    if (item.epoch > wanted or (item.epoch == wanted and item.frame > desired)) break;
                    consumed += 1;
                    if (item.epoch == wanted and item.frame == desired) {
                        if (original_frame.inferred) {
                            samples = item.samples;
                            valid = 1;
                        }
                        break;
                    }
                    expired += 1;
                }
                dry_frames += @intFromBool(valid == 0 and original_frame.inferred);
            }
            self.dry[slot] = .{ .sample = raw, .epoch = packet.epoch, .inferred = active };
            for (b.outputs[0..stems], samples) |port, sample| port[i] = sample;
            if (b.outputs.len > stems) b.outputs[stems][i] = .{ valid, valid };
        }
        if (consumed != 0) _ = self.output.discard(consumed);
        addCount(&self.expired, expired);
        addCount(&self.fallback, dry_frames);
    }
};

test "async inference wakes for a full model chunk and releases while parked" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const Model = struct {
        called: std.atomic.Value(usize) = .init(0),

        fn process(context: *anyopaque, input: []const Stereo, output: []StemFrame, _: bool) bool {
            const model: *@This() = @ptrCast(@alignCast(context));
            for (input, output) |sample, *frame| frame.* = .{ sample, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
            _ = model.called.fetchAdd(1, .release);
            return true;
        }
        fn close(_: *anyopaque) void {}
    };
    var model: Model = .{};
    const node = try Async.create(std.testing.allocator, .{
        .context = &model,
        .process = Model.process,
        .close = Model.close,
        .chunk_frames = 8,
    }, 16, 32);
    defer node.release();

    for (0..200) |_| {
        if (node.input_ready.parked.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expect(node.input_ready.parked.load(.acquire));
    const input: [4]Stereo = @splat(.{ 0.25, 0.5 });
    var output: [stems][4]Stereo = undefined;
    var ports: [stems][]Stereo = undefined;
    for (&ports, &output) |*port, *samples| port.* = samples;
    var block: graph.Block = .{
        .format = .{ .sample_rate = 48000 },
        .first_frame = 0,
        .frames = input.len,
        .inputs = &.{&input},
        .outputs = &ports,
        .external = &.{},
    };
    const idle = node.input_ready.ticket();
    node.process(block);
    try std.testing.expectEqual(idle, node.input_ready.ticket());
    block.first_frame += block.frames;
    node.process(block);
    for (0..200) |_| {
        if (node.output.available() == 8 and node.input_ready.parked.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(@as(usize, 8), node.output.available());
    try std.testing.expectEqual(@as(usize, 1), model.called.load(.acquire));
    try std.testing.expect(node.input_ready.parked.load(.acquire));
}
