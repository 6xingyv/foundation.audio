const std = @import("std");
const nodes = @import("node.zig");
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
    input: [max_ports][]Stereo = undefined,
    output: [max_ports][]Stereo = undefined,
    ready: bool = false,
    pending_reset: bool = true,

    pub fn init(a: std.mem.Allocator, node: Node) !Quantum {
        var result = Quantum{ .size = node.quantum };
        for (result.input[0..node.inputs.len]) |*buffer| buffer.* = try a.alloc(Stereo, node.quantum);
        for (result.output[0..node.outputs]) |*buffer| buffer.* = try a.alloc(Stereo, node.quantum);
        return result;
    }

    fn process(self: *Quantum, step: *const Step, b: Block) void {
        for (0..b.frames) |i| {
            if (self.cursor == 0) self.start = b.first_frame + i;
            for (b.inputs, self.input[0..b.inputs.len]) |src, staging| {
                staging[self.cursor] = src[i];
            }
            for (b.outputs, self.output[0..b.outputs.len]) |out, queued| {
                out[i] = if (self.ready) queued[self.cursor] else .{ 0, 0 };
            }
            self.cursor += 1;
            if (self.cursor != self.size) continue;
            var view: [max_ports][]const Stereo = undefined;
            for (self.input[0..b.inputs.len], view[0..b.inputs.len]) |input, *out| out.* = input;
            step.vtable.process(step.context, .{
                .format = b.format,
                .first_frame = self.start,
                .frames = self.size,
                .inputs = view[0..b.inputs.len],
                .outputs = self.output[0..b.outputs.len],
                .external = &.{},
                .discontinuity = self.pending_reset,
            });
            self.cursor = 0;
            self.ready = true;
            self.pending_reset = false;
        }
    }
};
pub const Step = struct {
    context: *anyopaque,
    vtable: *const VTable,
    inputs: [max_ports]Input = undefined,
    outputs: [max_ports]usize = undefined,
    input_count: usize,
    output_count: usize,
    bypass: bool,
    rate: u32,
    quantum: ?Quantum,
};

pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    format: Format,
    steps: []Step,
    buffers: []@Vector(2, f32),
    slots: []Slot,
    outputs: []Input,
    latency: usize,
    discontinuity: bool = true,
    owned_contexts: [4]?struct { context: *anyopaque, release: *const fn (*anyopaque) void } = @splat(null),

    pub fn destroy(self: *Plan) void {
        for (self.owned_contexts) |owner| if (owner) |entry| entry.release(entry.context);
        var arena = self.arena;
        arena.deinit();
    }

    fn buffer(self: *Plan, slot: usize) []Stereo {
        return self.slots[slot].storage[0..self.slots[slot].frames];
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
        std.debug.assert(frames <= block_frames and outputs.len == self.outputs.len);
        for (self.steps) |*step| {
            const first = frameAtRate(first_frame, self.format.sample_rate, step.rate);
            const count: usize = @intCast(frameAtRate(first_frame + frames, self.format.sample_rate, step.rate) - first);
            var inputs: [max_ports][]const Stereo = undefined;
            var result: [max_ports][]Stereo = undefined;
            const ins = inputs[0..step.input_count];
            const outs = result[0..step.output_count];
            for (step.inputs[0..step.input_count], ins) |*input, *slice| {
                slice.* = input.samples(self.buffer(input.slot), count);
            }
            for (step.outputs[0..step.output_count], outs) |slot, *slice| {
                self.slots[slot].frames = count;
                slice.* = self.buffer(slot);
            }
            if (step.bypass) {
                for (ins, outs) |src, dst| @memcpy(dst, src);
            } else if (count != 0) {
                const block: Block = .{
                    .format = .{ .sample_rate = step.rate, .layout = self.format.layout },
                    .first_frame = first,
                    .frames = count,
                    .inputs = ins,
                    .outputs = outs,
                    .external = external,
                    .discontinuity = self.discontinuity,
                };
                if (step.quantum) |*quantum| quantum.process(step, block) else step.vtable.process(step.context, block);
            }
        }
        for (self.outputs, outputs) |*sink, dst| {
            @memcpy(dst[0..frames], sink.samples(self.buffer(sink.slot), frames));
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
