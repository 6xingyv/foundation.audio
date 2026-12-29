const std = @import("std");
const U64 = @import("../atomic.zig").U64;
const ios = @import("builtin").os.tag == .ios;

pub const Point = extern struct {
    media_time_us: u64,
    graph_frame: u64,
    render_time_ns: u64,
    generation: u64,
    sample_rate: u32,
    latency_frames: u32,
    presentation_time_ns: u64 = 0,
};

/// A single writable clock, read independently by lyrics or the backend.
/// The callback writes once per block, including the offset within the block.
pub const Clock = struct {
    version: std.atomic.Value(u32) = .init(0),
    media: U64 = .init(0),
    frame: U64 = .init(0),
    rendered: U64 = .init(0),
    generation: U64 = .init(0),
    presented: U64 = .init(0),
    rate: std.atomic.Value(u32) = .init(0),
    latency: std.atomic.Value(u32) = .init(0),
    transition_id: U64 = .init(0),
    backend_queue_clock: std.atomic.Value(bool) = .init(false),

    pub const Tagged = struct { point: Point, transition_id: u64, backend_queue_clock: bool };

    pub fn publish(self: *Clock, point: Point) void {
        self.publishTagged(point, 0, false);
    }

    pub fn publishTagged(self: *Clock, point: Point, transition: u64, backend_queue: bool) void {
        const version = self.version.load(.seq_cst);
        self.version.store(version +% 1, .seq_cst);
        self.media.store(point.media_time_us, .seq_cst);
        self.frame.store(point.graph_frame, .seq_cst);
        self.rendered.store(point.render_time_ns, .seq_cst);
        self.generation.store(point.generation, .seq_cst);
        self.presented.store(point.presentation_time_ns, .seq_cst);
        self.rate.store(point.sample_rate, .seq_cst);
        self.latency.store(point.latency_frames, .seq_cst);
        if (ios) {
            self.transition_id.store(transition, .seq_cst);
            self.backend_queue_clock.store(backend_queue, .seq_cst);
        }
        self.version.store(version +% 2, .seq_cst);
    }

    /// Caller quiesces the sole publisher before invalidating.
    pub fn invalidate(self: *Clock) void {
        const v = self.version.load(.seq_cst);
        self.version.store(v +% 1, .seq_cst);
        self.rate.store(0, .seq_cst);
        self.version.store(v +% 2, .seq_cst);
    }

    pub fn read(self: *const Clock) ?Point {
        return if (self.readTagged()) |tagged| tagged.point else null;
    }

    pub fn readTagged(self: *const Clock) ?Tagged {
        for (0..4) |_| {
            const start = self.version.load(.seq_cst);
            if (start & 1 != 0) continue;
            const result: Point = .{
                .media_time_us = self.media.load(.seq_cst),
                .graph_frame = self.frame.load(.seq_cst),
                .render_time_ns = self.rendered.load(.seq_cst),
                .generation = self.generation.load(.seq_cst),
                .sample_rate = self.rate.load(.seq_cst),
                .latency_frames = self.latency.load(.seq_cst),
                .presentation_time_ns = self.presented.load(.seq_cst),
            };
            const transition = if (ios) self.transition_id.load(.seq_cst) else 0;
            const backend_queue = if (ios) self.backend_queue_clock.load(.seq_cst) else false;
            if (self.version.load(.seq_cst) == start and result.sample_rate != 0)
                return .{ .point = result, .transition_id = transition, .backend_queue_clock = backend_queue };
        }
        return null;
    }
};

/// Snapshot copied by the optional v1 ABI without changing the existing clock.
pub const OverlapPoint = extern struct {
    outgoing_us: u64,
    incoming_us: u64,
    render_time_ns: u64,
    presentation_time_ns: u64,
    observed_time_ns: u64 = 0,
    generation: u64,
    next_transition_id: u64,
    progress: f32,
    mode: u32,
    device_clock: u32,
    reserved: u32 = 0,
};

/// Single real-time publisher; readers never lock or wait for the audio thread.
pub const OverlapClock = struct {
    version: std.atomic.Value(u32) = .init(0),
    fields: [7]U64 = @splat(.init(0)),
    gate: std.atomic.Value(u32) = .init(0),
    successor: std.atomic.Value(u32) = .init(0),
    pub const Tagged = struct { point: OverlapPoint, successor: u32 };

    pub fn publish(self: *OverlapClock, point: OverlapPoint) void {
        self.publishTagged(point, 0);
    }

    pub fn publishTagged(self: *OverlapClock, point: OverlapPoint, successor: u32) void {
        const version = self.version.load(.seq_cst);
        self.version.store(version +% 1, .seq_cst);
        const fields = [7]u64{
            point.outgoing_us, point.incoming_us, point.render_time_ns, point.presentation_time_ns,
            point.generation, point.next_transition_id, @as(u32, @bitCast(point.progress)),
        };
        for (&self.fields, fields) |*field, value| field.store(value, .seq_cst);
        self.successor.store(successor, .seq_cst);
        self.gate.store(point.mode | (point.device_clock << 8), .seq_cst);
        self.version.store(version +% 2, .seq_cst);
    }

    pub fn invalidate(self: *OverlapClock) void {
        if (self.gate.load(.monotonic) == 0) return;
        const version = self.version.load(.seq_cst);
        self.version.store(version +% 1, .seq_cst);
        self.gate.store(0, .seq_cst);
        self.version.store(version +% 2, .seq_cst);
    }

    pub fn read(self: *const OverlapClock) ?OverlapPoint {
        return if (self.readTagged()) |tagged| tagged.point else null;
    }

    pub fn readTagged(self: *const OverlapClock) ?Tagged {
        for (0..4) |_| {
            const version = self.version.load(.seq_cst);
            if (version & 1 != 0) continue;
            const gate = self.gate.load(.seq_cst);
            if (gate == 0) return null;
            var copy: [7]u64 = undefined;
            for (&copy, &self.fields) |*out, *field| out.* = field.load(.seq_cst);
            const successor = self.successor.load(.seq_cst);
            if (self.version.load(.seq_cst) == version) return .{ .successor = successor, .point = .{
                .outgoing_us = copy[0], .incoming_us = copy[1], .render_time_ns = copy[2],
                .presentation_time_ns = copy[3], .generation = copy[4], .next_transition_id = copy[5],
                .progress = @bitCast(@as(u32, @intCast(copy[6]))), .mode = gate & 0xff,
                .device_clock = gate >> 8,
            } };
        }
        return null;
    }
};
