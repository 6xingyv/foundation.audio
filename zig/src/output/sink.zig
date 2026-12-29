const std = @import("std");
const formats = @import("../graph/format.zig");
const backend = @import("backend.zig");

pub fn layoutOf(pcm: *const backend.Pcm) !formats.Layout {
    if (pcm.sample_rate == 0 or pcm.encoding != .f32) return error.InvalidOutputFormat;
    const channel_map = pcm.orderedMap() orelse return error.InvalidOutputLayout;
    var speakers: [formats.max_channels]formats.Speaker = undefined;
    for (channel_map, speakers[0..channel_map.len]) |channel, *speaker| speaker.* = try speakerFor(channel);
    return if (std.mem.eql(formats.Speaker, speakers[0..channel_map.len], &.{ .front_left, .front_right }))
        .stereo
    else if (channel_map.len == 1 and channel_map[0] == .mono)
        .mono
    else
        .{ .custom = try formats.SpeakerLayout.init(speakers[0..channel_map.len]) };
}

fn speakerFor(channel: backend.Channel) !formats.Speaker {
    // Do not share integer representations: device encodings are ABI values.
    return switch (channel) {
        .unknown => error.InvalidOutputLayout,
        .mono => .mono,
        .front_left => .front_left,
        .front_right => .front_right,
        .front_center => .front_center,
        .lfe => .lfe,
        .back_left => .back_left,
        .back_right => .back_right,
        .front_left_of_center => .front_left_of_center,
        .front_right_of_center => .front_right_of_center,
        .back_center => .back_center,
        .side_left => .side_left,
        .side_right => .side_right,
        .top_center => .top_center,
        .top_front_left => .top_front_left,
        .top_front_center => .top_front_center,
        .top_front_right => .top_front_right,
        .top_back_left => .top_back_left,
        .top_back_center => .top_back_center,
        .top_back_right => .top_back_right,
    };
}

pub const Policy = enum {
    /// Require an identity/reorder route for every source speaker. Unused
    /// destination speakers are silent, not fabricated surround.
    direct,
    /// Explicit compatibility route for a known speaker bed to stereo/mono.
    /// LFE is not folded implicitly, and unidentified channels are rejected.
    fold_to_stereo,
};

pub const Mapper = struct {
    source: formats.Layout,
    destination: formats.Layout,
    source_channels: usize,
    destination_channels: usize,
    rows: [formats.max_channels][formats.max_channels]f32 = @splat(@splat(0)),
    identity: bool,

    pub fn init(source: formats.Layout, destination: formats.Layout, policy: Policy) !Mapper {
        if (!source.valid() or !destination.valid()) return error.InvalidOutputLayout;
        const src = source.speakers();
        const dst = destination.speakers();
        var self: Mapper = .{
            .source = source,
            .destination = destination,
            .source_channels = src.len,
            .destination_channels = dst.len,
            .identity = source.eql(&destination),
        };
        const stereo: formats.Layout = .stereo;
        const mono: formats.Layout = .mono;
        if (source.eql(&mono) and destination.eql(&stereo)) {
            self.rows[0][0] = 1;
            self.rows[1][0] = 1;
            return self;
        }
        if (policy == .fold_to_stereo and (destination.eql(&stereo) or destination.eql(&mono))) {
            for (src, 0..) |speaker, index| {
                const pair = try fold(speaker);
                if (destination.eql(&mono)) {
                    self.rows[0][index] = (pair[0] + pair[1]) * 0.5;
                } else {
                    self.rows[0][index] = pair[0];
                    self.rows[1][index] = pair[1];
                }
            }
            return self;
        }
        for (src, 0..) |position, index| {
            const channel = std.mem.indexOfScalar(formats.Speaker, dst, position) orelse return error.UnsupportedOutputRoute;
            self.rows[channel][index] = 1;
        }
        return self;
    }

    fn fold(speaker: formats.Speaker) ![2]f32 {
        const down: f32 = 1 / @sqrt(@as(f32, 2));
        return switch (speaker) {
            .mono => .{ 1, 1 },
            .front_left => .{ 1, 0 },
            .front_right => .{ 0, 1 },
            .front_center, .back_center, .top_center, .top_front_center, .top_back_center, .bottom_front_center => .{ down, down },
            .side_left, .back_left, .front_left_of_center, .top_front_left, .top_back_left, .top_side_left, .bottom_front_left, .wide_left => .{ down, 0 },
            .side_right, .back_right, .front_right_of_center, .top_front_right, .top_back_right, .top_side_right, .bottom_front_right, .wide_right => .{ 0, down },
            .lfe, .lfe2 => .{ 0, 0 },
            else => error.UnsupportedOutputRoute,
        };
    }

    pub fn apply(self: *const Mapper, input: []const f32, output: []f32) void {
        const frames = input.len / self.source_channels;
        std.debug.assert(input.len == frames * self.source_channels and output.len == frames * self.destination_channels);
        if (self.identity) {
            @memcpy(output, input);
            return;
        }
        for (0..frames) |frame| {
            const src = input[frame * self.source_channels ..][0..self.source_channels];
            const dst = output[frame * self.destination_channels ..][0..self.destination_channels];
            for (dst, self.rows[0..self.destination_channels]) |*sample, *row| {
                var value: f32 = 0;
                for (row[0..self.source_channels], src) |coefficient, x| value += coefficient * x;
                sample.* = value;
            }
        }
    }
};

test "stereo on a wide device is routed to labeled fronts only" {
    const layout: formats.Layout = .{ .custom = try formats.SpeakerLayout.init(&.{
        .front_center, .lfe, .front_left, .side_left, .front_right, .side_right,
    }) };
    const mapping = try Mapper.init(.stereo, layout, .direct);
    var output: [6]f32 = undefined;
    mapping.apply(&.{ 0.7, 0.4 }, &output);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0, 0.7, 0, 0.4, 0 }, &output);
}

test "fold-down is opt-in and omits the LFE bus" {
    try std.testing.expectError(error.UnsupportedOutputRoute, Mapper.init(.five_one, .stereo, .direct));
    const mapping = try Mapper.init(.five_one, .stereo, .fold_to_stereo);
    var output: [2]f32 = undefined;
    mapping.apply(&.{ 0, 0, 1, 100, 0, 0 }, &output);
    try std.testing.expectApproxEqAbs(@as(f32, 0.70710677), output[0], 0.000001);
    try std.testing.expectEqual(output[0], output[1]);
}
