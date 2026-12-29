const std = @import("std");
const backend = @import("backend.zig");
const max_channels = backend.max_output_channels;
const max_advertised = backend.max_advertised_formats;

pub const Pcm = extern struct {
    rate: u32 = 0,
    channels: u32 = 0,
    encoding: u32 = 0,
    map_known: u32 = 0,
    channel_map: [max_channels]u8 = @splat(0),

    fn from(input: *const backend.Pcm) Pcm {
        var out: Pcm = .{ .rate = input.sample_rate, .channels = input.channels, .encoding = @backingInt(input.encoding) };
        if (input.orderedMap()) |map| {
            out.map_known = 1;
            for (out.channel_map[0..map.len], map) |*value, channel| value.* = @backingInt(channel);
        }
        return out;
    }
};

pub const Advertised = extern struct {
    pcm: Pcm = .{},
    exclusive: u32 = 0,
};

pub const Info = extern struct {
    presentation_delay_ns: i64 = -1,
    route_generation: u32 = 0,
    kind: u32 = 0,
    layout_choice: u32 = 0,
    flags: u32 = 0,
    advertised_count: u32 = 0,
    reserved: u32 = 0,
    callback: Pcm = .{},
    backend_stream: Pcm = .{},
    system_mix: Pcm = .{},
    verified_endpoint: Pcm = .{},
    advertised: [max_advertised]Advertised = @splat(.{}),
    backend_name: [32]u8 = @splat(0),
    device_name: [256]u8 = @splat(0),

    pub const system_mix_known: u32 = 1;
    pub const endpoint_known: u32 = 2;
    pub const advertised_known: u32 = 4;

    pub fn from(input: *const backend.Formats, delay_ns: i64, generation: u32) Info {
        var result: Info = .{
            .presentation_delay_ns = @max(-1, delay_ns),
            .route_generation = generation,
            .kind = @backingInt(input.kind),
            .layout_choice = switch (input.layout_choice) {
                .explicit => 0,
                .verified_endpoint => 1,
                .stereo_fallback => 2,
            },
            .callback = Pcm.from(&input.callback),
            .backend_stream = Pcm.from(&input.backend_stream),
            .backend_name = input.backend_name,
            .device_name = input.device_name,
        };
        result.backend_name[result.backend_name.len - 1] = 0;
        result.device_name[result.device_name.len - 1] = 0;
        if (input.system_mix) |*format| {
            result.flags |= system_mix_known;
            result.system_mix = Pcm.from(format);
        }
        if (input.verified_endpoint) |*format| {
            result.flags |= endpoint_known;
            result.verified_endpoint = Pcm.from(format);
        }
        if (input.advertised_available and input.advertised_count <= max_advertised) {
            result.flags |= advertised_known;
            result.advertised_count = @intCast(input.advertised_count);
            for (input.advertised[0..input.advertised_count], result.advertised[0..input.advertised_count]) |*in, *out| {
                out.* = .{ .pcm = Pcm.from(&in.pcm), .exclusive = @intFromBool(in.exclusive) };
            }
        }
        return result;
    }
};

comptime {
    // JNI direct-buffer layout must be independent of host padding.
    if (@sizeOf(Pcm) != 48 or @sizeOf(Advertised) != 52 or @sizeOf(Info) != 3840 or
        @offsetOf(Info, "callback") != 32 or @offsetOf(Info, "advertised") != 224 or
        @offsetOf(Info, "backend_name") != 3552 or @offsetOf(Info, "device_name") != 3584)
        @compileError("Unexpected output info C/JNI wire layout");
}

pub const Choice = enum(u32) { automatic, mono, stereo, five_one, seven_one, five_one_four, seven_one_four };
const surround_5_1 = [_]backend.Channel{ .front_left, .front_right, .front_center, .lfe, .side_left, .side_right };
const surround_7_1 = surround_5_1 ++ [_]backend.Channel{ .back_left, .back_right };
const heights = [_]backend.Channel{ .top_front_left, .top_front_right, .top_back_left, .top_back_right };

pub fn namedRequest(choice: Choice, rate: u32) !?backend.Requested {
    const map: []const backend.Channel = switch (choice) {
        .automatic => return if (rate == 0) null else error.InvalidOutputLayout,
        .mono => &.{.mono},
        .stereo => &.{ .front_left, .front_right },
        .five_one => &surround_5_1,
        .seven_one => &surround_7_1,
        .five_one_four => &(surround_5_1 ++ heights),
        .seven_one_four => &(surround_7_1 ++ heights),
    };
    return .{ .sample_rate = rate, .channel_map = map };
}

test "wire represents independently confirmed formats and never guesses endpoint" {
    var formats: backend.Formats = .{ .layout_choice = .stereo_fallback };
    formats.callback = .{ .sample_rate = 48_000, .channels = 2, .encoding = .f32 };
    formats.callback.channel_map[0..2].* = .{ .front_left, .front_right };
    formats.backend_stream = .{ .sample_rate = 44_100, .channels = 6, .encoding = .s16 };
    const out = Info.from(&formats, -2, 7);
    try std.testing.expectEqual(@as(i64, -1), out.presentation_delay_ns);
    try std.testing.expectEqual(@as(u32, 7), out.route_generation);
    try std.testing.expectEqual(@as(u32, 0), out.flags);
    try std.testing.expectEqual(@as(u32, 48_000), out.callback.rate);
    try std.testing.expectEqual(@as(u32, 1), out.callback.map_known);
    try std.testing.expectEqual(@as(u32, 44_100), out.backend_stream.rate);
    try std.testing.expectEqual(@as(u32, 0), out.backend_stream.map_known);
    formats.system_mix = formats.backend_stream;
    formats.verified_endpoint = formats.callback;
    formats.advertised_available = true;
    const verified = Info.from(&formats, 50, 8);
    try std.testing.expectEqual(@as(u32, 7), verified.flags);
    try std.testing.expectEqual(@as(u32, 0), verified.advertised_count);
    try std.testing.expectEqual(@as(u32, 44_100), verified.system_mix.rate);
    try std.testing.expectEqual(@as(u32, 48_000), verified.verified_endpoint.rate);
}

test "named routes are ordered valid maps and automatic accepts no override" {
    try std.testing.expect((try namedRequest(.automatic, 0)) == null);
    try std.testing.expectError(error.InvalidOutputLayout, namedRequest(.automatic, 48_000));
    const value = (try namedRequest(.seven_one_four, 48_000)).?;
    try std.testing.expectEqual(@as(usize, 12), value.channel_map.len);
    try std.testing.expect(backend.validMap(value.channel_map));
    try std.testing.expectEqual(backend.Channel.side_left, value.channel_map[4]);
    try std.testing.expectEqual(backend.Channel.top_back_right, value.channel_map[11]);
}
