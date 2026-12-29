const std = @import("std");

pub const Stereo = [2]f32;
pub const max_channels = 32;

pub const Format = struct {
    sample_rate: u32,
    layout: Layout = .stereo,
};

pub const Speaker = enum(u8) {
    mono,
    front_left,
    front_right,
    front_center,
    lfe,
    side_left,
    side_right,
    back_left,
    back_right,
    back_center,
    top_front_left,
    top_front_right,
    top_front_center,
    top_back_left,
    top_back_right,
    top_back_center,
    top_center,
    top_side_left,
    top_side_right,
    front_left_of_center,
    front_right_of_center,
    bottom_front_left,
    bottom_front_right,
    bottom_front_center,
    lfe2,
    wide_left,
    wide_right,
    _,

    /// Discrete identities for calibrated custom layouts. These do not imply
    /// physical direction or correspond to a platform speaker mask.
    pub fn custom(index: u5) Speaker {
        return @fromBackingInt(@intCast(128 + @as(u8, index)));
    }
};

pub const SpeakerLayout = struct {
    count: u8,
    order: [max_channels]Speaker,

    pub fn init(order: []const Speaker) !SpeakerLayout {
        if (order.len == 0 or order.len > max_channels) return error.InvalidSpeakerLayout;
        var layout: SpeakerLayout = .{ .count = @intCast(order.len), .order = @splat(.mono) };
        @memcpy(layout.order[0..order.len], order);
        if (!layout.valid()) return error.InvalidSpeakerLayout;
        return layout;
    }

    fn valid(self: *const SpeakerLayout) bool {
        if (self.count == 0 or self.count > max_channels) return false;
        for (self.order[0..self.count], 0..) |channel, i| {
            if (channel == .mono and self.count != 1) return false;
            if (std.mem.indexOfScalar(Speaker, self.order[0..i], channel) != null) return false;
        }
        return true;
    }
};

const mono_order = [_]Speaker{.mono};
const stereo_order = [_]Speaker{ .front_left, .front_right };
const surround_5_1 = [_]Speaker{ .front_left, .front_right, .front_center, .lfe, .side_left, .side_right };
const surround_7_1 = surround_5_1 ++ [_]Speaker{ .back_left, .back_right };
const height_4 = [_]Speaker{ .top_front_left, .top_front_right, .top_back_left, .top_back_right };

/// Ordered PCM speaker identities. The order describes actual interleaved
/// samples, not a platform channel mask or a guessed device capability.
pub const Layout = union(enum) {
    mono,
    stereo,
    five_one,
    seven_one,
    five_one_four,
    seven_one_four,
    custom: SpeakerLayout,

    pub fn speakers(self: *const Layout) []const Speaker {
        return switch (self.*) {
            .mono => &mono_order,
            .stereo => &stereo_order,
            .five_one => &surround_5_1,
            .seven_one => &surround_7_1,
            .five_one_four => &(surround_5_1 ++ height_4),
            .seven_one_four => &(surround_7_1 ++ height_4),
            .custom => |*layout| layout.order[0..layout.count],
        };
    }

    pub fn valid(self: *const Layout) bool {
        return switch (self.*) {
            .custom => |*layout| layout.valid(),
            else => true,
        };
    }

    /// FL/FR identity is distinct from storage order; callers still keep and
    /// apply the actual order when mapping or packing.
    pub fn frontStereo(self: *const Layout) bool {
        const order = self.speakers();
        return order.len == 2 and ((order[0] == .front_left and order[1] == .front_right) or
            (order[0] == .front_right and order[1] == .front_left));
    }

    /// Ordinary mono and FL/FR are direct PCM Scene inputs, not spatial beds.
    /// E.g. a two-channel FC+LFE recording is not ordinary stereo.
    pub fn ordinaryPcm(self: *const Layout) bool {
        const order = self.speakers();
        return (order.len == 1 and (order[0] == .mono or order[0] == .front_center)) or
            self.frontStereo();
    }

    pub fn channels(self: *const Layout) usize {
        return self.speakers().len;
    }

    pub fn eql(self: *const Layout, other: *const Layout) bool {
        return std.mem.eql(Speaker, self.speakers(), other.speakers());
    }
};
