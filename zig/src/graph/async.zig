const std = @import("std");
const graph = @import("graph.zig");
const Ring = @import("../ring.zig").Ring;
const Stereo = graph.Stereo;

pub const stems = 4;
pub const StemFrame = [stems]Stereo;
const Input = struct { frame: u64, sample: Stereo, reset: bool };
const Output = struct { frame: u64, samples: StemFrame };

pub const Kernel = struct {
    context: *anyopaque,
    process: *const fn (*anyopaque, []const Stereo, []StemFrame, bool) bool,
    close: *const fn (*anyopaque) void,
    sleep: *const fn () void,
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
    dry: []Stereo,
    work_input: []Stereo,
    work_output: []StemFrame,
    worker: std.Thread,
    running: std.atomic.Value(bool) = .init(true),
    ready: ?Output = null,
    reset_floor: u64 = 0,
    refs: usize = 1,
    voice_target: ?*const std.atomic.Value(u32) = null,

    pub fn create(a: std.mem.Allocator, kernel: Kernel, latency: usize, queue_capacity: usize) !*Async {
        if (kernel.chunk_frames == 0 or latency < kernel.chunk_frames + kernel.lookbehind_frames or queue_capacity <= latency)
            return error.InvalidAsyncLatency;
        const self = try a.create(Async);
        errdefer a.destroy(self);
        var input = try Ring(Input).init(a, queue_capacity);
        errdefer input.deinit(a);
        var output = try Ring(Output).init(a, queue_capacity);
        errdefer output.deinit(a);
        const dry = try a.alloc(Stereo, latency);
        errdefer a.free(dry);
        @memset(dry, .{ 0, 0 });
        const work_input = try a.alloc(Stereo, kernel.chunk_frames);
        errdefer a.free(work_input);
        const work_output = try a.alloc(StemFrame, kernel.chunk_frames);
        errdefer a.free(work_output);
        self.* = .{
            .allocator = a,
            .kernel = kernel,
            .latency = latency,
            .input = input,
            .output = output,
            .dry = dry,
            .work_input = work_input,
            .work_output = work_output,
            .worker = undefined,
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
        self.worker.join();
        self.kernel.close(self.kernel.context);
        const a = self.allocator;
        self.input.deinit(a);
        self.output.deinit(a);
        a.free(self.dry);
        a.free(self.work_input);
        a.free(self.work_output);
        a.destroy(self);
    }

    pub fn releaseContext(context: *anyopaque) void {
        const self: *Async = @ptrCast(@alignCast(context));
        self.release();
    }

    fn run(self: *Async) void {
        var first: u64 = 0;
        var count: usize = 0;
        var reset = true;
        var segment_start: u64 = 0;
        while (self.running.load(.acquire)) {
            var batch: [graph.block_frames]Input = undefined;
            const n = self.input.pop(&batch);
            if (n == 0) {
                self.kernel.sleep();
                continue;
            }
            for (batch[0..n]) |packet| {
                if (packet.reset or packet.frame != first + count) {
                    first = packet.frame;
                    count = 0;
                    reset = true;
                    segment_start = first;
                }
                self.work_input[count] = packet.sample;
                count += 1;
                if (count != self.work_input.len) continue;
                const silent = for (self.work_input) |sample| {
                    if (sample[0] != 0 or sample[1] != 0) break false;
                } else true;
                const success = !silent and self.kernel.process(self.kernel.context, self.work_input, self.work_output, reset);
                if (success) {
                    for (self.work_output, 0..) |samples, i| {
                        const stamp = first + i;
                        if (stamp - segment_start < self.kernel.lookbehind_frames) continue;
                        _ = self.output.push(&.{.{ .frame = stamp - self.kernel.lookbehind_frames, .samples = samples }});
                    }
                } else {
                    segment_start = first + count;
                }
                reset = !success;
                first += count;
                count = 0;
            }
        }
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
        var input: [graph.block_frames]Input = undefined;
        // Singing needs speech estimates between transitions too. An idle
        // incoming lane receives silence and the worker skips inference.
        const singing = if (self.voice_target) |gain| gain.load(.acquire) != @as(u32, @bitCast(@as(f32, 1))) else false;
        for (b.inputs[0][offset..][0..count], input[0..count], offset..) |sample, *packet, i| {
            const active = singing or b.inputs.len == 1 or b.inputs[1][i][1] > 1.5;
            packet.* = .{ .frame = b.first_frame + i, .sample = if (active) sample else .{ 0, 0 }, .reset = b.discontinuity and i == 0 };
        }
        _ = self.input.push(input[0..count]);
        for (input[0..count], offset..) |packet, i| {
            const slot: usize = @intCast(packet.frame % self.latency);
            // A missing inference result plays the time-aligned dry signal on
            // the accompaniment port, which keeps playback audible under load.
            var samples: StemFrame = @splat(.{ 0, 0 });
            var valid: f32 = 0;
            if (packet.reset) self.reset_floor = packet.frame;
            if (packet.frame >= self.latency + self.reset_floor) samples[3] = self.dry[slot];
            self.dry[slot] = packet.sample;
            if (packet.frame >= self.latency + self.reset_floor) {
                const desired = packet.frame - self.latency;
                // A bounded drain prevents a backed-up inference queue from
                // consuming an unbounded amount of the callback budget.
                var reads: usize = 0;
                while (reads < graph.block_frames) : (reads += 1) {
                    if (self.ready == null) {
                        var item: [1]Output = undefined;
                        if (self.output.pop(&item) == 0) break;
                        self.ready = item[0];
                    }
                    const item = self.ready.?;
                    if (item.frame > desired) break;
                    self.ready = null;
                    if (item.frame == desired) {
                        samples = item.samples;
                        valid = 1;
                        break;
                    }
                }
            }
            for (b.outputs[0..stems], samples) |port, sample| port[i] = sample;
            if (b.outputs.len > stems) b.outputs[stems][i] = .{ valid, valid };
        }
    }
};
