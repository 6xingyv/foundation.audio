const std = @import("std");
const U64 = @import("../atomic.zig").U64;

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
    rate: std.atomic.Value(u32) = .init(0),
    latency: std.atomic.Value(u32) = .init(0),

    pub fn publish(self: *Clock, point: Point) void {
        const version = self.version.load(.seq_cst);
        self.version.store(version +% 1, .seq_cst);
        self.media.store(point.media_time_us, .seq_cst);
        self.frame.store(point.graph_frame, .seq_cst);
        self.rendered.store(point.render_time_ns, .seq_cst);
        self.generation.store(point.generation, .seq_cst);
        self.rate.store(point.sample_rate, .seq_cst);
        self.latency.store(point.latency_frames, .seq_cst);
        self.version.store(version +% 2, .seq_cst);
    }

    pub fn read(self: *const Clock) ?Point {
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
            };
            if (self.version.load(.seq_cst) == start and result.sample_rate != 0) return result;
        }
        return null;
    }
};
