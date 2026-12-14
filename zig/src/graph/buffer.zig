const std = @import("std");
const formats = @import("format.zig");
const Stereo = formats.Stereo;
const Format = formats.Format;
const Layout = formats.Layout;
const framesUp = @import("latency.zig").framesUp;
const Src = @import("../nodes/resampler.zig").Resampler(2);
const Delay = @import("../nodes/delay.zig").Delay;

pub const Input = struct {
    slot: usize,
    src: ?Src = null,
    src_pad: usize = 0,
    src_filled: usize = 0,
    mapped: []Stereo = &.{},
    source_layout: Layout = .stereo,
    destination_layout: Layout = .stereo,
    delay: Delay,

    pub fn init(a: std.mem.Allocator, slot: usize, delay: usize, source: Format, destination: Format, capacity: usize) !Input {
        var result: Input = .{
            .slot = slot,
            .source_layout = source.layout,
            .destination_layout = destination.layout,
            .delay = try Delay.init(a, delay, capacity),
        };
        if (source.sample_rate != destination.sample_rate) {
            result.src = try Src.init(a, source.sample_rate, destination.sample_rate);
            result.src_pad = conversionDelay(source.sample_rate, destination.sample_rate);
        }
        if (result.src != null or source.layout != destination.layout) result.mapped = try a.alloc(Stereo, capacity);
        return result;
    }

    pub fn conversionDelay(source: u32, destination: u32) usize {
        if (source == destination) return 0;
        return framesUp(Src.radius + 2, source, destination) + 2;
    }

    fn map(self: *const Input, pcm: Stereo) Stereo {
        if (self.source_layout == self.destination_layout) return pcm;
        return if (self.source_layout == .mono) .{ pcm[0], pcm[0] } else .{ (pcm[0] + pcm[1]) * 0.5, 0 };
    }

    pub fn samples(self: *Input, source: []const Stereo, frames: usize) []const Stereo {
        const immediate = if (self.src) |*converter| converted: {
            // Feed in order, even when the destination emits zero frames in
            // this pull. The next pull continues at the same rational phase.
            for (source) |pcm| converter.put(self.map(pcm));
            for (self.mapped[0..frames]) |*out| {
                if (self.src_filled < self.src_pad) {
                    self.src_filled += 1;
                    out.* = .{ 0, 0 };
                } else out.* = converter.next() orelse .{ 0, 0 };
            }
            break :converted self.mapped[0..frames];
        } else if (self.mapped.len != 0) mapped: {
            for (source, self.mapped[0..frames]) |pcm, *out| out.* = self.map(pcm);
            break :mapped self.mapped[0..frames];
        } else source;
        return self.delay.process(immediate);
    }

    pub fn reset(self: *Input) void {
        if (self.src) |*converter| converter.reset();
        self.src_filled = 0;
        self.delay.reset();
    }
};

pub const Slot = struct { storage: []Stereo, frames: usize = 0 };
