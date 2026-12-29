const std = @import("std");
const formats = @import("format.zig");
const ports = @import("port.zig");
const runtime = @import("runtime.zig");
const Node = @import("node.zig").Node;
const Input = @import("buffer.zig").Input;
const Pool = @import("buffer_pool.zig").Pool;
const framesUp = @import("latency.zig").framesUp;
const Format = formats.Format;
const Layout = formats.Layout;
const Port = ports.Port;
const max_ports = ports.max_ports;
const Plan = runtime.Plan;
const Step = runtime.Step;
const Quantum = runtime.Quantum;
const block_frames = runtime.block_frames;
const none = std.math.maxInt(usize);

/// The edge entering a DSP node can request a neutral fold independently
/// of the presentation device. Scene tracks compile both possible routes
/// off the audio thread and select between them without allocating.
pub const CompileContext = struct {
    output_format: Format,
    spatial_enabled: bool,

    /// Preserve codec-native object/HOA contracts. A labeled multichannel PCM
    /// presentation gets a room-free bed contract regardless of physical order.
    pub fn classify(source: @import("../decode/block.zig").Format) @import("../decode/block.zig").Format {
        if (source == .pcm and !source.pcm.ordinaryPcm())
            return .{ .channel_bed = source.pcm };
        return source;
    }

    pub fn route(self: CompileContext, source: @import("../decode/block.zig").Format, mix: ports.Mix) enum { speakers, binaural } {
        if (mix != .presentation or !self.spatial_enabled or !self.output_format.layout.eql(&@as(Layout, .stereo))) return .speakers;
        // Explicit headphone policy is enforced by the route gate above and
        // Slot's intent: a direct-stereo presentation selects the dry mapper.
        // Neutral inputs never reach this branch, even if the device is wet.
        _ = source;
        return .binaural;
    }
};

fn signalAt(signals: []const ports.Signal, index: usize) ports.Signal {
    return if (signals.len == 0) .pcm else signals[index];
}

fn layoutAt(layouts: []const Layout, index: usize) Layout {
    return if (layouts.len == 0) .stereo else layouts[index];
}

pub fn compile(backing: std.mem.Allocator, format: Format, nodes: []const Node, outputs: []const Port) !*Plan {
    if (!format.layout.valid() or format.sample_rate == 0 or nodes.len == 0 or outputs.len == 0 or outputs.len > max_ports)
        return error.InvalidGraph;
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    var scratch = std.heap.ArenaAllocator.init(backing);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    const order = try tmp.alloc(usize, nodes.len);
    const rank = try tmp.alloc(usize, nodes.len);
    @memset(rank, none);
    for (nodes) |node| {
        if (node.outputs == 0 or node.outputs > max_ports or node.inputs.len > max_ports or
            (node.bypass and node.inputs.len != node.outputs) or
            (node.input_layouts.len != 0 and node.input_layouts.len != node.inputs.len) or
            (node.output_layouts.len != 0 and node.output_layouts.len != node.outputs) or
            (node.input_mix.len != 0 and node.input_mix.len != node.inputs.len) or
            (node.input_signals.len != 0 and node.input_signals.len != node.inputs.len) or
            (node.output_signals.len != 0 and node.output_signals.len != node.outputs) or
            node.quantum > 65536 or (node.external_port != null and
            (node.quantum != 0 or node.inputs.len != 0 or node.outputs != 1)) or
            (node.vtable == null and node.pcm_process == null and node.spatial_input == null) or
            (node.spatial_input != null and (node.external_port == null or node.bypass)))
            return error.InvalidNode;
        if (node.spatial_input) |adapter| {
            const expected = adapter.outputLayout();
            if (node.output_layouts.len != 1 or !node.output_layouts[0].eql(expected))
                return error.InvalidSpatialRoute;
            const rate = switch (adapter) {
                .binaural => |input| input.sample_rate,
                .ambisonic_binaural => |input| input.sampleRate(),
                else => format.sample_rate,
            };
            if (rate != format.sample_rate) return error.HrirSampleRateMismatch;
        }
        for (node.input_layouts) |*layout| if (!layout.valid()) return error.InvalidNode;
        for (node.output_layouts) |*layout| if (!layout.valid()) return error.InvalidNode;
        if (node.pcm_process == null and node.external_port == null and !node.bypass) {
            const stereo: Layout = .stereo;
            for (node.input_layouts) |*layout| if (!layout.eql(&stereo)) return error.StereoNodeRequiresStereo;
            for (node.output_layouts) |*layout| if (!layout.eql(&stereo)) return error.StereoNodeRequiresStereo;
        }
        if (node.bypass) {
            for (0..node.outputs) |port| {
                const input = layoutAt(node.input_layouts, port);
                const output = layoutAt(node.output_layouts, port);
                if (!input.eql(&output) or signalAt(node.input_signals, port) != signalAt(node.output_signals, port))
                    return error.BypassLayoutMismatch;
            }
        }
        for (node.inputs) |p| try validatePort(nodes, p);
    }
    for (nodes) |node| {
        for (node.inputs, 0..) |p, i| {
            if (signalAt(nodes[p.node].output_signals, p.index) != signalAt(node.input_signals, i))
                return error.SignalTypeMismatch;
        }
    }
    for (outputs) |p| {
        try validatePort(nodes, p);
        if (signalAt(nodes[p.node].output_signals, p.index) != .pcm) return error.ControlIsNotAudio;
    }
    // A node becomes runnable only after all producers have been placed.
    for (order, 0..) |*placed, i| {
        for (nodes, 0..) |node, index| {
            if (rank[index] != none) continue;
            for (node.inputs) |p| {
                if (rank[p.node] == none) break;
            } else {
                placed.* = index;
                rank[index] = i;
                break;
            }
        } else return error.Cycle;
    }

    const used_through = try tmp.alloc([max_ports]usize, nodes.len);
    for (used_through, rank) |*last, first| @memset(last, first);
    for (nodes, rank) |node, i| for (node.inputs) |p| {
        used_through[p.node][p.index] = @max(used_through[p.node][p.index], i);
    };
    for (outputs) |p| used_through[p.node][p.index] = order.len;

    // The sink owns the clock. Propagate its constraints backwards. An
    // explicit clock at a producer wins; conflicting consumers get
    // independent conversion edges instead of changing that producer.
    const rates = try tmp.alloc(u32, nodes.len);
    const requested = try tmp.alloc(u32, nodes.len);
    @memset(requested, 0);
    for (outputs) |p| requested[p.node] = format.sample_rate;
    var stride: usize = block_frames;
    var reverse = order.len;
    while (reverse > 0) {
        reverse -= 1;
        const index = order[reverse];
        const node = nodes[index];
        const rate = if (node.external_port != null) format.sample_rate else if (node.sample_rate != 0 and !node.bypass) node.sample_rate else if (requested[index] != 0) requested[index] else format.sample_rate;
        if (rate < 8000 or rate > 384000 or format.sample_rate < 8000 or format.sample_rate > 384000)
            return error.UnsupportedSampleRate;
        rates[index] = rate;
        stride = @max(stride, framesUp(block_frames, format.sample_rate, rate));
        for (node.inputs) |p| {
            const demand = &requested[p.node];
            if (demand.* == 0) demand.* = rate else if (demand.* != rate) demand.* = format.sample_rate;
        }
    }

    const steps = try a.alloc(Step, nodes.len);
    const slot_for = try tmp.alloc([max_ports]usize, nodes.len);
    const path_latency = try tmp.alloc(usize, nodes.len);
    var pool = try Pool.init(tmp, try std.math.mul(usize, nodes.len, max_ports));
    for (order, steps, 0..) |index, *step, i| {
        const node = nodes[index];
        const rate = rates[index];
        var arrival: usize = 0;
        for (node.inputs) |p| {
            const signal = signalAt(nodes[p.node].output_signals, p.index);
            const edge = framesUp(Input.conversionDelay(rates[p.node], rate, signal), rate, format.sample_rate);
            arrival = @max(arrival, path_latency[p.node] + edge);
        }
        const intrinsic = if (node.bypass) 0 else try std.math.add(usize, node.latency, node.quantum);
        path_latency[index] = try std.math.add(usize, arrival, framesUp(intrinsic, rate, format.sample_rate));
        step.* = .{
            .context = node.context,
            .vtable = node.vtable,
            .pcm_process = node.pcm_process,
            .external_port = node.external_port,
            .spatial_input = node.spatial_input,
            .input_count = node.inputs.len,
            .output_count = node.outputs,
            .bypass = node.bypass,
            .rate = rate,
            .quantum = null,
        };
        for (node.inputs, step.inputs[0..step.input_count], 0..) |p, *input, input_index| {
            const src: Format = .{ .sample_rate = rates[p.node], .layout = layoutAt(nodes[p.node].output_layouts, p.index) };
            const dst: Format = .{ .sample_rate = rate, .layout = layoutAt(node.input_layouts, input_index) };
            step.input_layouts[input_index] = dst.layout;
            const signal = signalAt(node.input_signals, input_index);
            const edge = framesUp(Input.conversionDelay(src.sample_rate, rate, signal), rate, format.sample_rate);
            const delay = framesUp(arrival - path_latency[p.node] - edge, format.sample_rate, rate);
            const mix = if (node.input_mix.len == 0) .exact else node.input_mix[input_index];
            if (mix == .neutral and (signal != .pcm or dst.layout != .stereo)) return error.InvalidNeutralInput;
            input.* = try Input.initMix(a, slot_for[p.node][p.index], delay, src, dst, stride, signal, mix);
        }
        for (step.outputs[0..node.outputs], 0..) |*output, port| {
            const layout = layoutAt(node.output_layouts, port);
            step.output_layouts[port] = layout;
            // External sources borrow the supplied buffer for the duration of a pull.
            const slot = pool.claim(i, used_through[index][port], if (node.external_port == null or node.spatial_input != null) layout.channels() else 0);
            output.* = slot;
            slot_for[index][port] = slot;
        }
        if (!node.bypass and node.quantum != 0) step.quantum = try Quantum.init(a, node.quantum, step);
    }
    const result = try a.create(Plan);
    const sinks = try a.alloc(Input, outputs.len);
    var latency: usize = 0;
    for (outputs) |p| latency = @max(latency, path_latency[p.node] + Input.conversionDelay(rates[p.node], format.sample_rate, .pcm));
    for (outputs, sinks) |p, *sink| {
        const source: Format = .{ .sample_rate = rates[p.node], .layout = layoutAt(nodes[p.node].output_layouts, p.index) };
        const delay = latency - path_latency[p.node] - Input.conversionDelay(source.sample_rate, format.sample_rate, .pcm);
        sink.* = try Input.init(a, slot_for[p.node][p.index], delay, source, format, stride, .pcm);
    }
    const buffers = try pool.allocate(a, stride);
    result.* = .{
        .arena = undefined,
        .format = format,
        .steps = steps,
        .buffers = buffers.memory,
        .slots = buffers.slots,
        .outputs = sinks,
        .latency = latency,
    };
    for (nodes) |node| {
        for (node.input_mix, 0..) |mix, index| {
            if (mix != .neutral) continue;
            const producer = nodes[node.inputs[index].node];
            if (producer.external_port) |port| {
                if (port >= max_ports) return error.InvalidPort;
                result.neutral_inputs.set(port);
            }
        }
    }
    result.arena = arena;
    return result;
}

fn validatePort(nodes: []const Node, p: Port) !void {
    if (p.node >= nodes.len or p.index >= nodes[p.node].outputs) return error.InvalidPort;
}
