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

fn layoutAt(layouts: []const Layout, index: usize) Layout {
    return if (layouts.len == 0) .stereo else layouts[index];
}

pub fn compile(backing: std.mem.Allocator, format: Format, nodes: []const Node, outputs: []const Port) !*Plan {
    if (format.sample_rate == 0 or nodes.len == 0 or outputs.len == 0 or outputs.len > max_ports)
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
            node.quantum > 65536 or (node.from_external_clock and node.quantum != 0))
            return error.InvalidNode;
        for (node.inputs) |p| try validatePort(nodes, p);
    }
    for (outputs) |p| try validatePort(nodes, p);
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
        const rate = if (node.from_external_clock) format.sample_rate else if (node.sample_rate != 0 and !node.bypass) node.sample_rate else if (requested[index] != 0) requested[index] else format.sample_rate;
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
    var pool: Pool = .{ .busy_through = try tmp.alloc(usize, try std.math.mul(usize, nodes.len, max_ports)) };
    for (order, steps, 0..) |index, *step, i| {
        const node = nodes[index];
        const rate = rates[index];
        const quantum = if (node.bypass or node.quantum == 0) null else try Quantum.init(a, node);
        var arrival: usize = 0;
        for (node.inputs) |p| {
            const edge = framesUp(Input.conversionDelay(rates[p.node], rate), rate, format.sample_rate);
            arrival = @max(arrival, path_latency[p.node] + edge);
        }
        const intrinsic = if (node.bypass) 0 else try std.math.add(usize, node.latency, node.quantum);
        path_latency[index] = try std.math.add(usize, arrival, framesUp(intrinsic, rate, format.sample_rate));
        step.* = .{
            .context = node.context,
            .vtable = node.vtable,
            .input_count = node.inputs.len,
            .output_count = node.outputs,
            .bypass = node.bypass,
            .rate = rate,
            .quantum = quantum,
        };
        for (node.inputs, step.inputs[0..step.input_count], 0..) |p, *input, input_index| {
            const src: Format = .{ .sample_rate = rates[p.node], .layout = layoutAt(nodes[p.node].output_layouts, p.index) };
            const dst: Format = .{ .sample_rate = rate, .layout = layoutAt(node.input_layouts, input_index) };
            const edge = framesUp(Input.conversionDelay(src.sample_rate, rate), rate, format.sample_rate);
            const delay = framesUp(arrival - path_latency[p.node] - edge, format.sample_rate, rate);
            input.* = try Input.init(a, slot_for[p.node][p.index], delay, src, dst, stride);
        }
        for (step.outputs[0..node.outputs], 0..) |*output, port| {
            const slot = pool.claim(i, used_through[index][port]);
            output.* = slot;
            slot_for[index][port] = slot;
        }
    }
    const result = try a.create(Plan);
    const sinks = try a.alloc(Input, outputs.len);
    var latency: usize = 0;
    for (outputs) |p| latency = @max(latency, path_latency[p.node] + Input.conversionDelay(rates[p.node], format.sample_rate));
    for (outputs, sinks) |p, *sink| {
        const source: Format = .{ .sample_rate = rates[p.node], .layout = layoutAt(nodes[p.node].output_layouts, p.index) };
        const delay = latency - path_latency[p.node] - Input.conversionDelay(source.sample_rate, format.sample_rate);
        sink.* = try Input.init(a, slot_for[p.node][p.index], delay, source, format, stride);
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
    result.arena = arena;
    return result;
}

fn validatePort(nodes: []const Node, p: Port) !void {
    if (p.node >= nodes.len or p.index >= nodes[p.node].outputs) return error.InvalidPort;
}
