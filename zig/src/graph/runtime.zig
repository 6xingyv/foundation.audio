const std = @import("std");
const RenderTime = @import("../spatial/head_pose.zig").RenderTime;
const nodes = @import("node.zig");
const spatial = @import("../spatial/input.zig");
const buffers = @import("buffer.zig");
const formats = @import("format.zig");
const max_ports = @import("port.zig").max_ports;
const Node = nodes.Node;
const Block = nodes.Block;
const VTable = nodes.VTable;
const Input = buffers.Input;
const Slot = buffers.Slot;
const Stereo = formats.Stereo;
const Format = formats.Format;

pub const block_frames = 128;

pub const Quantum = struct {
    size: usize,
    cursor: usize = 0,
    start: u64 = 0,
    input: [max_ports][]f32 = undefined,
    output: [max_ports][]f32 = undefined,
    ready: bool = false,
    pending_reset: bool = true,

    pub fn init(a: std.mem.Allocator, size: usize, step: *const Step) !Quantum {
        var result = Quantum{ .size = size };
        for (result.input[0..step.input_count], step.input_layouts[0..step.input_count]) |*buffer, *layout| {
            buffer.* = try a.alloc(f32, size * layout.channels());
        }
        for (result.output[0..step.output_count], step.output_layouts[0..step.output_count]) |*buffer, *layout| {
            buffer.* = try a.alloc(f32, size * layout.channels());
        }
        return result;
    }

    fn process(self: *Quantum, step: *const Step, first: u64, frames: usize, ins: []const []const f32, outs: []const []f32) void {
        for (0..frames) |i| {
            if (self.cursor == 0) self.start = first + i;
            for (ins, self.input[0..step.input_count], step.input_layouts[0..step.input_count]) |source, staging, *layout| {
                const channels = layout.channels();
                @memcpy(staging[self.cursor * channels ..][0..channels], source[i * channels ..][0..channels]);
            }
            for (outs, self.output[0..step.output_count], step.output_layouts[0..step.output_count]) |out, queued, *layout| {
                const channels = layout.channels();
                const destination = out[i * channels ..][0..channels];
                if (self.ready) @memcpy(destination, queued[self.cursor * channels ..][0..channels]) else @memset(destination, 0);
            }
            self.cursor += 1;
            if (self.cursor != self.size) continue;
            var view: [max_ports][]const f32 = undefined;
            for (self.input[0..ins.len], view[0..ins.len]) |input, *out| out.* = input;
            step.process(self.start, self.size, view[0..ins.len], self.output[0..outs.len], self.pending_reset, &.{});
            self.cursor = 0;
            self.ready = true;
            self.pending_reset = false;
        }
    }
};

pub const Step = struct {
    context: *anyopaque,
    vtable: ?*const VTable,
    pcm_process: ?nodes.PcmProcess,
    external_port: ?usize,
    spatial_input: ?spatial.Adapter,
    inputs: [max_ports]Input = undefined,
    outputs: [max_ports]usize = undefined,
    input_layouts: [max_ports]formats.Layout = undefined,
    output_layouts: [max_ports]formats.Layout = undefined,
    input_count: usize,
    output_count: usize,
    bypass: bool,
    rate: u32,
    quantum: ?Quantum,

    fn process(self: *const Step, first: u64, frames: usize, ins: []const []const f32, outs: []const []f32, discontinuity: bool, external: []const []const Stereo) void {
        if (self.pcm_process) |pcm_process| {
            pcm_process(self.context, .{
                .sample_rate = self.rate,
                .first_frame = first,
                .frames = frames,
                .inputs = ins,
                .outputs = outs,
                .input_layouts = self.input_layouts[0..self.input_count],
                .output_layouts = self.output_layouts[0..self.output_count],
                .discontinuity = discontinuity,
            });
            return;
        }
        var input: [max_ports][]const Stereo = undefined;
        var output: [max_ports][]Stereo = undefined;
        for (ins, input[0..ins.len]) |samples, *view| view.* = buffers.stereo(samples);
        for (outs, output[0..outs.len]) |samples, *view| view.* = buffers.stereo(samples);
        self.vtable.?.process(self.context, .{
            .format = .{ .sample_rate = self.rate },
            .first_frame = first,
            .frames = frames,
            .inputs = input[0..ins.len],
            .outputs = output[0..outs.len],
            .external = external,
            .discontinuity = discontinuity,
        });
    }
};

pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    format: Format,
    steps: []Step,
    buffers: []@Vector(2, f32),
    slots: []Slot,
    outputs: []Input,
    latency: usize,
    neutral_inputs: std.StaticBitSet(@import("port.zig").max_ports) = .empty,
    discontinuity: bool = true,
    owned_contexts: [4]?struct { context: *anyopaque, release: *const fn (*anyopaque) void } = @splat(null),

    pub fn destroy(self: *Plan) void {
        for (self.owned_contexts) |owner| if (owner) |entry| entry.release(entry.context);
        var arena = self.arena;
        arena.deinit();
    }

    pub fn resetDelays(self: *Plan) void {
        self.discontinuity = true;
        for (self.steps) |*step| {
            for (step.inputs[0..step.input_count]) |*input| {
                input.reset();
            }
            if (step.quantum) |*quantum| {
                quantum.cursor = 0;
                quantum.ready = false;
                quantum.pending_reset = true;
            }
        }
        for (self.outputs) |*output| {
            output.reset();
        }
    }

    pub fn pull(self: *Plan, first_frame: u64, frames: usize, external: []const []const Stereo, outputs: []const []Stereo) void {
        std.debug.assert(self.format.layout == .stereo);
        self.pullInternal(first_frame, frames, external, outputs, .stereo, .none, external);
    }

    /// Ordered, interleaved device-facing PCM; block sizes are always frames.
    pub fn pullPcm(self: *Plan, first_frame: u64, frames: usize, external: []const []const f32, outputs: []const []f32) void {
        self.pullInternal(first_frame, frames, external, outputs, .pcm, .none, &.{});
    }

    /// Named PCM inputs can share a graph with legacy stereo control ports.
    pub fn pullPcmWithControls(self: *Plan, first_frame: u64, frames: usize, external: []const []const f32, controls: []const []const Stereo, outputs: []const []f32) void {
        self.pullInternal(first_frame, frames, external, outputs, .pcm, .none, controls);
    }

    /// Scenes are validated on the producer side and borrowed for the pull.
    /// Each authored object is rendered before PCM-only downstream stages.
    pub fn pullSignals(self: *Plan, first_frame: u64, frames: usize, external: []const spatial.Source, outputs: []const []f32) void {
        self.pullSignalsAt(first_frame, frames, external, outputs, null);
    }

    /// The optional timestamp is for the first physical output frame, in the
    /// pose provider's monotonic domain. Compensate the compiled downstream
    /// graph delay before asking the binaural renderer for a pose.
    pub fn pullSignalsAt(self: *Plan, first_frame: u64, frames: usize, external: []const spatial.Source, outputs: []const []f32, presentation_ns: ?u64) void {
        self.pullSignalsWithTime(first_frame, frames, external, outputs, RenderTime.fromPrediction(presentation_ns));
    }

    pub fn pullSignalsWithTime(self: *Plan, first_frame: u64, frames: usize, external: []const spatial.Source, outputs: []const []f32, time: RenderTime) void {
        const latency_ns = @as(u64, @intCast(self.latency)) * std.time.ns_per_s / self.format.sample_rate;
        self.pullInternal(first_frame, frames, external, outputs, .signals, time.advance(latency_ns), &.{});
    }

    const Io = enum { stereo, pcm, signals };

    fn pullInternal(self: *Plan, first_frame: u64, frames: usize, external: anytype, outputs: anytype, comptime io: Io, time: RenderTime, controls: []const []const Stereo) void {
        std.debug.assert(frames <= block_frames and outputs.len == self.outputs.len);
        for (self.steps) |*step| {
            if (step.external_port) |port| {
                const count = frames * step.output_layouts[0].channels();
                const slot = &self.slots[step.outputs[0]];
                slot.first_frame = first_frame;
                if (step.spatial_input) |adapter| {
                    std.debug.assert(io == .signals);
                    if (io != .signals) unreachable;
                    const output = slot.storage[0..count];
                    switch (adapter) {
                        .speakers => |input| {
                            const prepared = external[port].objects;
                            std.debug.assert(prepared.input == input and prepared.block.frames == frames);
                            input.renderer.render(prepared.block, &input.routes, output);
                        },
                        .binaural => |input| {
                            const prepared = external[port].binaural;
                            std.debug.assert(prepared.renderer == input and prepared.block.frames == frames);
                            input.renderAt(prepared.block, time, self.discontinuity, buffers.stereo(output));
                        },
                        .ambisonics => |input| {
                            const prepared = external[port].ambisonics;
                            std.debug.assert(prepared.input == input);
                            input.matrix.decode(output, prepared.planes) catch unreachable;
                        },
                        .ambisonic_binaural => |input| {
                            const prepared = external[port].ambisonic_binaural;
                            std.debug.assert(prepared.input == input);
                            input.renderAt(prepared, time, self.discontinuity, buffers.stereo(output));
                        },
                    }
                    slot.samples = output;
                } else {
                    const source = switch (io) {
                        .stereo => buffers.interleaved(external[port]),
                        .pcm => external[port],
                        .signals => external[port].pcm,
                    };
                    slot.samples = source[0..count];
                }
                continue;
            }
            const first = frameAtRate(first_frame, self.format.sample_rate, step.rate);
            const count: usize = @intCast(frameAtRate(first_frame + frames, self.format.sample_rate, step.rate) - first);
            var inputs: [max_ports][]const f32 = undefined;
            var result: [max_ports][]f32 = undefined;
            const ins = inputs[0..step.input_count];
            const outs = result[0..step.output_count];
            for (step.inputs[0..step.input_count], ins) |*input, *slice| {
                slice.* = input.samples(self.slots[input.slot], count, first);
            }
            for (step.outputs[0..step.output_count], outs, step.output_layouts[0..step.output_count]) |id, *slice, *layout| {
                const slot = &self.slots[id];
                slice.* = slot.storage[0 .. count * layout.channels()];
                slot.samples = slice.*;
                slot.first_frame = first;
            }
            if (step.bypass) {
                for (ins, outs) |source, destination| @memcpy(destination, source);
            } else if (count != 0) {
                if (step.quantum) |*quantum| quantum.process(step, first, count, ins, outs) else step.process(first, count, ins, outs, self.discontinuity, controls);
            }
        }
        for (self.outputs, outputs) |*sink, destination| {
            const dst = if (io == .stereo) buffers.interleaved(destination) else destination;
            @memcpy(dst[0 .. frames * sink.channels_out], sink.samples(self.slots[sink.slot], frames, first_frame));
        }
        self.discontinuity = false;
    }

    fn frameAtRate(frame: u64, from: u32, to: u32) u64 {
        if (from == to) return frame;
        return @intCast(@as(u128, frame) * to / from);
    }
};

/// One control publisher and one renderer. Superseded plans are reclaimed on
/// the control thread. If it has not reclaimed the previous one yet, the current
/// plan stays audible for another block.
pub const Live = struct {
    current: *Plan,
    pending: std.atomic.Value(?*Plan) = .init(null),
    retired: std.atomic.Value(?*Plan) = .init(null),

    pub fn publish(self: *Live, next: *Plan) void {
        self.collect();
        if (self.pending.swap(next, .acq_rel)) |stale| stale.destroy();
    }

    pub fn collect(self: *Live) void {
        if (self.retired.swap(null, .acq_rel)) |previous| previous.destroy();
    }

    pub fn atBlockBoundary(self: *Live) *Plan {
        if (self.retired.load(.acquire) == null) {
            if (self.pending.swap(null, .acq_rel)) |next| {
                const previous = self.current;
                self.current = next;
                self.retired.store(previous, .release);
            }
        }
        return self.current;
    }

    pub fn deinit(self: *Live) void {
        self.collect();
        if (self.pending.swap(null, .acq_rel)) |next| next.destroy();
        self.current.destroy();
    }
};
