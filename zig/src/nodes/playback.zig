const std = @import("std");

const graph = @import("../graph/graph.zig");

const Async = @import("../graph/async.zig").Async;
const Filter = @import("equalizer.zig").Filter;
const Lane = @import("stem_lane.zig").Lane;
const StemMixer = @import("stem_mixer.zig").StemMixer;
const transition = @import("transition.zig");
const TransitionMixer = transition.TransitionMixer;
const SeparatedMixer = transition.SeparatedMixer;

pub const PlaybackNodes = struct {
    outgoing: graph.External = .{ .port = 0 },
    incoming: graph.External = .{ .port = 1 },
    controls: graph.External = .{ .port = 2 },
    flags: graph.External = .{ .port = 3 },
    timing: graph.External = .{ .port = 4 },
    transition_style: graph.External = .{ .port = transition.style_port },
    outgoing_filter: Filter,
    incoming_filter: Filter,
    mixer: TransitionMixer = .{},
    separated_mixer: SeparatedMixer,
    stems: StemMixer = .{},

    pub fn init(settings: *const std.atomic.Value(u32)) PlaybackNodes {
        return .{
            .outgoing_filter = .{ .settings = settings },
            .incoming_filter = .{ .settings = settings },
            .separated_mixer = .{ .settings = settings },
        };
    }

    pub fn compile(self: *PlaybackNodes, a: std.mem.Allocator, sample_rate: u32, eq_enabled: bool, separator: ?*Async) !*graph.Plan {
        const sources = [_]graph.Node{
            graph.Node.bind(&self.outgoing, &.{}, 1),
            graph.Node.bind(&self.incoming, &.{}, 1),
            graph.Node.bind(&self.controls, &.{}, 1),
            graph.Node.bind(&self.flags, &.{}, 1),
        };
        var storage: [9]graph.Node = undefined;
        var nodes: std.ArrayList(graph.Node) = .initBuffer(&storage);
        nodes.appendSliceAssumeCapacity(&sources);
        var outgoing: graph.Port = .{ .node = 0 };
        var incoming: graph.Port = .{ .node = 1 };
        const control: graph.Port = .{ .node = 2 };
        const flags: graph.Port = .{ .node = 3 };
        const stem_inputs: []const graph.Port = &.{
            .{ .node = 4, .index = 0 }, .{ .node = 4, .index = 1 },
            .{ .node = 4, .index = 2 }, .{ .node = 4, .index = 3 },
        };
        const split_inputs = [_]graph.Port{outgoing};
        if (separator) |async_node| {
            var node = graph.Node.bind(async_node, &split_inputs, 4);
            node.latency = async_node.latency;
            node.sample_rate = @import("separation.zig").sample_rate;
            nodes.appendAssumeCapacity(node);
            outgoing.node = nodes.items.len;
            nodes.appendAssumeCapacity(graph.Node.bind(&self.stems, stem_inputs, 1));
        }
        const lead_inputs = [_]graph.Port{ outgoing, flags };
        const next_inputs = [_]graph.Port{ incoming, flags };
        if (eq_enabled) {
            outgoing.node = nodes.items.len;
            nodes.appendAssumeCapacity(graph.Node.bind(&self.outgoing_filter, &lead_inputs, 1));
            incoming.node = nodes.items.len;
            nodes.appendAssumeCapacity(graph.Node.bind(&self.incoming_filter, &next_inputs, 1));
        }
        const sink: graph.Port = .{ .node = nodes.items.len };
        nodes.appendAssumeCapacity(graph.Node.bind(&self.mixer, &.{ outgoing, incoming, control, flags }, 1));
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
        const lead_input = [_]graph.Port{ .{ .node = 0 }, .{ .node = 3 } };
        const next_input = [_]graph.Port{ .{ .node = 1 }, .{ .node = 3 } };
        var lead_split = graph.Node.bind(lead, &lead_input, 5);
        var next_split = graph.Node.bind(next, &next_input, 5);
        lead_split.sample_rate = @import("separation.zig").sample_rate;
        next_split.sample_rate = lead_split.sample_rate;
        lead_split.latency = lead.latency;
        next_split.latency = next.latency;
        const lead_inputs = stemInputs(0, 5);
        const next_inputs = stemInputs(1, 6);
        var lead_mix = graph.Node.bind(lead_lane, &lead_inputs, 6);
        var next_mix = graph.Node.bind(next_lane, &next_inputs, 6);
        lead_mix.latency = lead_lane.delay;
        next_mix.latency = next_lane.delay;
        const final_inputs = [_]graph.Port{
            .{ .node = 7, .index = 0 }, .{ .node = 7, .index = 1 }, .{ .node = 7, .index = 2 },
            .{ .node = 7, .index = 3 }, .{ .node = 7, .index = 4 }, .{ .node = 7, .index = 5 },
            .{ .node = 8, .index = 0 }, .{ .node = 8, .index = 1 }, .{ .node = 8, .index = 2 },
            .{ .node = 8, .index = 3 }, .{ .node = 8, .index = 4 }, .{ .node = 8, .index = 5 },
            .{ .node = 2 }, .{ .node = 3 }, .{ .node = 9 },
        };
        const nodes = [_]graph.Node{
            graph.Node.bind(&self.outgoing, &.{}, 1), graph.Node.bind(&self.incoming, &.{}, 1),
            graph.Node.bind(&self.controls, &.{}, 1), graph.Node.bind(&self.flags, &.{}, 1),
            graph.Node.bind(&self.timing, &.{}, 1),   lead_split,
            next_split,                               lead_mix,
            next_mix,                                 graph.Node.bind(&self.transition_style, &.{}, 1),
            graph.Node.bind(&self.separated_mixer, &final_inputs, 1),
        };
        const plan = try graph.compile(a, .{ .sample_rate = rate }, &nodes, &.{.{ .node = 10 }});
        lead.retain();
        next.retain();
        plan.owned_contexts = .{
            .{ .context = lead, .release = Async.releaseContext }, .{ .context = next, .release = Async.releaseContext },
            .{ .context = lead_lane, .release = Lane.release },    .{ .context = next_lane, .release = Lane.release },
        };
        return plan;
    }

    fn stemInputs(dry: usize, split: usize) [9]graph.Port {
        return .{ .{ .node = dry }, .{ .node = split, .index = 0 }, .{ .node = split, .index = 1 }, .{ .node = split, .index = 2 }, .{ .node = split, .index = 3 }, .{ .node = split, .index = 4 }, .{ .node = 2 }, .{ .node = 4 }, .{ .node = 9 } };
    }
};
