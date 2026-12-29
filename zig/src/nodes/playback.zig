const std = @import("std");

const graph = @import("../graph/graph.zig");

const Async = @import("../graph/async.zig").Async;
const Filter = @import("equalizer.zig").Filter;
const Lane = @import("stem_lane.zig").Lane;
const StemMixer = @import("stem_mixer.zig").StemMixer;
const transition = @import("transition.zig");
const presentation = @import("program_presentation.zig");
const TransitionMixer = transition.TransitionMixer;
const SeparatedMixer = transition.SeparatedMixer;

pub const PlaybackNodes = struct {
    source_layout: graph.Layout = .stereo,
    outgoing: graph.External = .{ .port = 0 },
    incoming: graph.External = .{ .port = 1 },
    controls: graph.External = .{ .port = 2 },
    flags: graph.External = .{ .port = 3 },
    timing: graph.External = .{ .port = 4 },
    separator_epoch: graph.External = .{ .port = 7 },
    transition_style: graph.External = .{ .port = transition.style_port },
    outgoing_filter: Filter,
    incoming_filter: Filter,
    mixer: TransitionMixer = .{},
    separated_mixer: SeparatedMixer,
    stems: StemMixer = .{},
    program_presentation: presentation.Context = .{},
    lane_routes: graph.External = .{ .port = presentation.control_port },
    incoming_epoch: IncomingEpoch = .{},
    ordinary_gate: [2]OrdinaryGate = .{ .{ .lane = 0 }, .{ .lane = 1 } },

    const IncomingEpoch = struct {
        pub fn process(_: *IncomingEpoch, block: graph.Block) void {
            for (block.inputs[0], block.outputs[0]) |markers, *out| out.* = @splat(markers[1]);
        }
    };

    const OrdinaryGate = struct {
        lane: usize,

        pub fn process(self: *OrdinaryGate, block: graph.Block) void {
            for (block.inputs[0], block.outputs[0]) |input, *out| {
                out.* = @splat(if (input[self.lane] > 0) 1 else 0);
            }
        }
    };

    fn gate(self: *PlaybackNodes, lane: usize, controls: []const graph.Port) graph.Node {
        var node = graph.Node.bind(&self.ordinary_gate[lane], controls, 1);
        node.input_signals = &.{.control};
        node.output_signals = &.{.control};
        return node;
    }

    /// Bind once before publishing the first Plan. The callback updates the
    /// invocation context, not these pointers or any compiled node.
    pub fn enablePresentation(self: *PlaybackNodes) void {
        self.mixer.presentation = &self.program_presentation;
        self.separated_mixer.presentation = &self.program_presentation;
    }

    pub fn init(settings: *const std.atomic.Value(u32)) PlaybackNodes {
        return .{
            .outgoing_filter = .{ .settings = settings },
            .incoming_filter = .{ .settings = settings },
            .separated_mixer = .{ .settings = settings },
        };
    }

    fn audio(self: *PlaybackNodes, source: *graph.External) graph.Node {
        var node = graph.Node.bind(source, &.{}, 1);
        node.output_layouts = (&self.source_layout)[0..1];
        return node;
    }

    fn control(source: *graph.External) graph.Node {
        var node = graph.Node.bind(source, &.{}, 1);
        node.output_signals = &.{.control};
        return node;
    }

    pub fn compile(self: *PlaybackNodes, a: std.mem.Allocator, sample_rate: u32, eq_enabled: bool, separator: ?*Async) !*graph.Plan {
        const sources = [_]graph.Node{
            self.audio(&self.outgoing),
            self.audio(&self.incoming),
            control(&self.controls),
            control(&self.flags),
            control(&self.separator_epoch),
        };
        var storage: [12]graph.Node = undefined;
        var nodes: std.ArrayList(graph.Node) = .initBuffer(&storage);
        nodes.appendSliceAssumeCapacity(&sources);
        var outgoing: graph.Port = .{ .node = 0 };
        var incoming: graph.Port = .{ .node = 1 };
        const envelope: graph.Port = .{ .node = 2 };
        const flags: graph.Port = .{ .node = 3 };
        const have_routes = self.mixer.presentation != null;
        const route: graph.Port = .{ .node = 5 + @as(usize, if (separator != null) 2 else 0) + @as(usize, if (eq_enabled) 2 else 0) };
        const gate_input = [_]graph.Port{route};
        const stem_inputs = [_]graph.Port{
            .{ .node = 5, .index = 0 }, .{ .node = 5, .index = 1 },
            .{ .node = 5, .index = 2 }, .{ .node = 5, .index = 3 },
            outgoing, route,
        };
        const split_inputs = [_]graph.Port{ outgoing, flags, .{ .node = 4 }, .{ .node = route.node + 1 } };
        if (separator) |async_node| {
            const input_count: usize = if (have_routes) 4 else 3;
            var node = graph.Node.bind(async_node, split_inputs[0..input_count], 4);
            node.input_mix = (&[_]graph.Mix{ .neutral, .exact, .exact, .exact })[0..input_count];
            node.input_signals = (&[_]graph.Signal{ .pcm, .control, .control, .control })[0..input_count];
            node.latency = async_node.latency;
            node.sample_rate = @import("separation.zig").sample_rate;
            nodes.appendAssumeCapacity(node);
            outgoing.node = nodes.items.len;
            const stem_count: usize = if (have_routes) 6 else 4;
            var stems = graph.Node.bind(&self.stems, stem_inputs[0..stem_count], 1);
            stems.input_signals = (&[_]graph.Signal{ .pcm, .pcm, .pcm, .pcm, .pcm, .control })[0..stem_count];
            nodes.appendAssumeCapacity(stems);
        }
        const lead_inputs = [_]graph.Port{ outgoing, flags };
        const next_inputs = [_]graph.Port{ incoming, flags, route };
        if (eq_enabled) {
            outgoing.node = nodes.items.len;
            var filter = graph.Node.bind(&self.outgoing_filter, &lead_inputs, 1);
            filter.input_signals = &.{ .pcm, .control };
            nodes.appendAssumeCapacity(filter);
            incoming.node = nodes.items.len;
            const next_count: usize = if (have_routes) 3 else 2;
            var next_filter = graph.Node.bind(&self.incoming_filter, next_inputs[0..next_count], 1);
            if (separator != null) next_filter.input_mix = (&[_]graph.Mix{ .neutral, .exact, .exact })[0..next_count];
            next_filter.input_signals = (&[_]graph.Signal{ .pcm, .control, .control })[0..next_count];
            nodes.appendAssumeCapacity(next_filter);
        }
        if (have_routes) {
            std.debug.assert(route.node == nodes.items.len);
            nodes.appendAssumeCapacity(control(&self.lane_routes));
            if (separator != null) nodes.appendAssumeCapacity(self.gate(0, &gate_input));
        }
        const sink: graph.Port = .{ .node = nodes.items.len };
        const mix_inputs = [_]graph.Port{ outgoing, incoming, envelope, flags, route };
        const count: usize = if (have_routes) mix_inputs.len else mix_inputs.len - 1;
        var mixer = graph.Node.bind(&self.mixer, mix_inputs[0..count], 1);
        mixer.input_signals = (&[_]graph.Signal{ .pcm, .pcm, .control, .control, .control })[0..count];
        nodes.appendAssumeCapacity(mixer);
        const plan = try graph.compile(a, .{ .sample_rate = sample_rate }, nodes.items, &.{sink});
        if (separator) |async_node| {
            async_node.retain();
            plan.owned_contexts[0] = .{ .context = async_node, .release = Async.releaseContext };
        }
        return plan;
    }

    pub fn compileSeparated(self: *PlaybackNodes, a: std.mem.Allocator, rate: u32, lead: *Async, next: *Async) !*graph.Plan {
        const lead_lane = try Lane.create(a, rate, 0);
        errdefer Lane.release(lead_lane);
        const next_lane = try Lane.create(a, rate, 1);
        errdefer Lane.release(next_lane);
        const have_routes = self.separated_mixer.presentation != null;
        const gate_input = [_]graph.Port{.{ .node = 12 }};
        const lead_input = [_]graph.Port{ .{ .node = 0 }, .{ .node = 3 }, .{ .node = 11 }, .{ .node = 13 } };
        const next_input = [_]graph.Port{
            .{ .node = 1 }, .{ .node = 3 }, .{ .node = if (have_routes) 15 else 11 },
            .{ .node = 14 }, .{ .node = 2 },
        };
        const split_count: usize = if (have_routes) 4 else 3;
        const native_mobile = @import("builtin").abi == .android or @import("builtin").os.tag == .ios;
        const next_count: usize = if (have_routes and native_mobile) 5 else split_count;
        var lead_split = graph.Node.bind(lead, lead_input[0..split_count], 5);
        var next_split = graph.Node.bind(next, next_input[0..next_count], 5);
        lead_split.sample_rate = @import("separation.zig").sample_rate;
        next_split.sample_rate = lead_split.sample_rate;
        lead_split.input_mix = (&[_]graph.Mix{ .neutral, .exact, .exact, .exact })[0..split_count];
        next_split.input_mix = (&[_]graph.Mix{ .neutral, .exact, .exact, .exact, .exact })[0..next_count];
        lead_split.input_signals = (&[_]graph.Signal{ .pcm, .control, .control, .control })[0..split_count];
        next_split.input_signals = (&[_]graph.Signal{ .pcm, .control, .control, .control, .control })[0..next_count];
        lead_split.output_signals = &.{ .pcm, .pcm, .pcm, .pcm, .control };
        next_split.output_signals = lead_split.output_signals;
        lead_split.latency = lead.latency;
        next_split.latency = next.latency;
        const lead_inputs = stemInputs(0, 5);
        const next_inputs = stemInputs(1, 6);
        const stem_count: usize = if (have_routes) 10 else 9;
        var lead_mix = graph.Node.bind(lead_lane, lead_inputs[0..stem_count], 6);
        var next_mix = graph.Node.bind(next_lane, next_inputs[0..stem_count], 6);
        var next_epoch = graph.Node.bind(&self.incoming_epoch, &.{.{ .node = 11 }}, 1);
        next_epoch.input_signals = &.{.control};
        next_epoch.output_signals = &.{.control};
        lead_mix.latency = lead_lane.delay;
        next_mix.latency = next_lane.delay;
        lead_mix.input_mix = (&[_]graph.Mix{ .neutral, .exact, .exact, .exact, .exact, .exact, .exact, .exact, .exact, .exact })[0..stem_count];
        next_mix.input_mix = lead_mix.input_mix;
        lead_mix.input_signals = (&[_]graph.Signal{ .pcm, .pcm, .pcm, .pcm, .pcm, .control, .control, .control, .control, .control })[0..stem_count];
        next_mix.input_signals = lead_mix.input_signals;
        lead_mix.output_signals = &.{ .pcm, .pcm, .pcm, .pcm, .pcm, .control };
        next_mix.output_signals = lead_mix.output_signals;
        const final_inputs = [_]graph.Port{
            .{ .node = 7, .index = 0 }, .{ .node = 7, .index = 1 }, .{ .node = 7, .index = 2 },
            .{ .node = 7, .index = 3 }, .{ .node = 7, .index = 4 }, .{ .node = 7, .index = 5 },
            .{ .node = 8, .index = 0 }, .{ .node = 8, .index = 1 }, .{ .node = 8, .index = 2 },
            .{ .node = 8, .index = 3 }, .{ .node = 8, .index = 4 }, .{ .node = 8, .index = 5 },
            .{ .node = 2 },             .{ .node = 3 },             .{ .node = 9 }, .{ .node = 12 },
        };
        const count: usize = if (have_routes) final_inputs.len else final_inputs.len - 1;
        var mixer = graph.Node.bind(&self.separated_mixer, final_inputs[0..count], 1);
        mixer.input_signals = (&[_]graph.Signal{
            .pcm,     .pcm,     .pcm,     .pcm, .pcm, .control,
            .pcm,     .pcm,     .pcm,     .pcm, .pcm, .control,
            .control, .control, .control, .control,
        })[0..count];
        const nodes = [_]graph.Node{
            self.audio(&self.outgoing), self.audio(&self.incoming),
            control(&self.controls),    control(&self.flags),
            control(&self.timing),      lead_split,
            next_split,                 lead_mix,
            next_mix,                   control(&self.transition_style),
            mixer,                      control(&self.separator_epoch),
            control(&self.lane_routes), self.gate(0, &gate_input), self.gate(1, &gate_input), next_epoch,
        };
        const plan = try graph.compile(a, .{ .sample_rate = rate }, nodes[0 .. if (have_routes) nodes.len else nodes.len - 4], &.{.{ .node = 10 }});
        lead.retain();
        next.retain();
        plan.owned_contexts = .{
            .{ .context = lead, .release = Async.releaseContext }, .{ .context = next, .release = Async.releaseContext },
            .{ .context = lead_lane, .release = Lane.release },    .{ .context = next_lane, .release = Lane.release },
        };
        return plan;
    }

    fn stemInputs(dry: usize, split: usize) [10]graph.Port {
        return .{ .{ .node = dry }, .{ .node = split, .index = 0 }, .{ .node = split, .index = 1 }, .{ .node = split, .index = 2 }, .{ .node = split, .index = 3 }, .{ .node = split, .index = 4 }, .{ .node = 2 }, .{ .node = 4 }, .{ .node = 9 }, .{ .node = 11 } };
    }
};
