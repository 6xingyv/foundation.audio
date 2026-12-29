const std = @import("std");
const c = @import("../c.zig").api;
const backend = @import("backend.zig");
const Render = backend.Render;
const Device = backend.Device;

pub fn openDefault(render: Render, context: *anyopaque) !Device {
    return openConfigured(render, context, .{});
}

/// Negotiate from a positively reported endpoint layout only, never a backend
/// convention or guessed hardware. Opened devices are stopped until the caller
/// sets up the Graph and starts them. Explicit manual selection uses openConfigured.
pub fn openAutomatic(render: Render, context: *anyopaque) !Device {
    return openAutomaticAtRate(render, context, 0);
}

/// A fixed callback rate lets a long-lived graph/decoder clock survive device
/// changes. Miniaudio converts to the new backend stream rate independently.
pub fn openAutomaticAtRate(render: Render, context: *anyopaque, rate: u32) !Device {
    var initial = try openConfigured(render, context, .{ .sample_rate = rate });
    initial.open_formats.layout_choice = .stereo_fallback;
    const candidate = automaticRequest(&initial.open_formats, rate) orelse return initial;
    if (!initial.routeChanged() and carriesLayout(&initial.open_formats, candidate)) {
        initial.open_formats.layout_choice = .verified_endpoint;
        return initial;
    }
    // No two-device overlap: ALSA or platform-exclusive devices may reject a
    // second open while the first endpoint still owns the stream.
    initial.ops.close(initial.context);
    var replacement = openConfigured(render, context, candidate) catch return openFallback(render, context, rate);
    if (replacement.routeChanged()) {
        replacement.ops.close(replacement.context);
        return openFallback(render, context, rate);
    }
    const negotiable = automaticRequest(&replacement.open_formats, rate);
    if (negotiable == null or !carriesLayout(&replacement.open_formats, negotiable.?)) {
        replacement.ops.close(replacement.context);
        return openFallback(render, context, rate);
    }
    replacement.open_formats.layout_choice = .verified_endpoint;
    return replacement;
}

fn openFallback(render: Render, context: *anyopaque, rate: u32) !Device {
    var fallback = try openConfigured(render, context, .{ .sample_rate = rate });
    fallback.open_formats.layout_choice = .stereo_fallback;
    return fallback;
}

fn androidRoute(context: *anyopaque) i32 {
    return c.fa_device_unspatialized_android_route(context);
}

fn automaticRequest(snapshot: *const backend.Formats, rate: u32) ?backend.Requested {
    // Preserve the existing automatic CoreAudio layout policy. Discovering
    // a headphone tag must not by itself force the program bus to stereo.
    if (snapshot.kind == .virtual or
        (snapshot.kind == .headphones and @import("builtin").os.tag != .macos)) return null;
    const preferred = if (snapshot.verified_endpoint != null) &snapshot.verified_endpoint.? else return null;
    if (preferred.sample_rate == 0) return null;
    return .{ .sample_rate = if (rate == 0) preferred.sample_rate else rate, .channel_map = preferred.orderedMap() orelse return null };
}

fn carriesLayout(snapshot: *const backend.Formats, requested: backend.Requested) bool {
    const callback = &snapshot.callback;
    if (callback.sample_rate != requested.sample_rate or
        !std.mem.eql(backend.Channel, callback.orderedMap() orelse return false, requested.channel_map)) return false;
    // A correct callback shape alone is insufficient: Miniaudio can accept
    // six input channels while feeding a stereo stream. Native channel order
    // can differ as long as all requested speaker roles can be routed.
    const stream = snapshot.backend_stream.orderedMap() orelse return false;
    for (requested.channel_map) |role| {
        if (std.mem.indexOfScalar(backend.Channel, stream, role) == null) return false;
    }
    return true;
}

/// Explicit callback layout override. The caller must configure its render
/// callback to use `open_formats.callback` before starting the device.
/// This does not require the physical backend to use the same PCM format.
pub fn openConfigured(render: Render, context: *anyopaque, requested: backend.Requested) !Device {
    if (!backend.validMap(requested.channel_map)) return error.InvalidOutputLayout;
    var native: c.fa_output_formats = undefined;
    const handle = c.fa_device_open_config(
        render,
        context,
        requested.sample_rate,
        @intCast(requested.channel_map.len),
        @ptrCast(requested.channel_map.ptr),
        requested.never_spatialize,
        &native,
    ) orelse return error.AudioDeviceUnavailable;
    errdefer c.fa_device_close(handle);
    var snapshot: backend.Formats = .{
        .callback = pcm(native.callback),
        .backend_stream = pcm(native.backend_stream),
        .system_mix = if (native.system_mix.sample_rate != 0 and native.system_mix.channels != 0)
            pcm(native.system_mix)
        else
            null,
        .verified_endpoint = if (native.verified_endpoint.sample_rate != 0) pcm(native.verified_endpoint) else null,
        .kind = std.enums.fromInt(backend.Kind, native.kind) orelse .unknown,
        .advertised_available = native.advertised_available != 0,
        .advertised_count = @min(native.advertised_count, backend.max_advertised_formats),
        .backend_name = native.backend_name,
        .device_name = native.device_name,
    };
    if (snapshot.callback.sample_rate == 0 or snapshot.callback.encoding != .f32 or
        (requested.sample_rate != 0 and requested.sample_rate != snapshot.callback.sample_rate) or
        !std.mem.eql(backend.Channel, snapshot.callback.orderedMap() orelse return error.InvalidOutputFormat, requested.channel_map))
        return error.InvalidOutputFormat;
    for (native.advertised[0..snapshot.advertised_count], snapshot.advertised[0..snapshot.advertised_count]) |item, *dest| {
        dest.* = .{ .pcm = pcm(item.pcm), .exclusive = item.exclusive != 0 };
    }
    return .{ .context = handle, .sample_rate = snapshot.callback.sample_rate, .ops = &default_ops, .open_formats = snapshot };
}

fn pcm(raw: c.fa_output_pcm) backend.Pcm {
    var result: backend.Pcm = .{
        .sample_rate = raw.sample_rate,
        .channels = raw.channels,
        .encoding = std.enums.fromInt(backend.Encoding, raw.encoding) orelse .unknown,
    };
    for (&result.channel_map, raw.channel_map) |*output, input| {
        output.* = std.enums.fromInt(backend.Channel, input) orelse .unknown;
    }
    return result;
}

const default_ops: Device.Ops = .{
    .start = startDefault,
    .stop = stopDefault,
    .close = closeDefault,
    .presentation_delay_ns = delayDefault,
    .unspatialized_android_route = androidRoute,
    .route_generation = routeGeneration,
    .desktop_route_stable = desktopRouteStable,
    .set_route_wakeup = setRouteWakeup,
    .ios_output_quiescent = if (@import("builtin").os.tag == .ios) iosOutputQuiescent else null,
};

fn iosOutputQuiescent(context: *anyopaque) bool {
    return c.fa_device_ios_output_quiescent(context);
}

fn startDefault(context: *anyopaque) bool {
    return c.fa_device_start(context) == 0;
}
fn stopDefault(context: *anyopaque) void {
    c.fa_device_stop(context);
}
fn closeDefault(context: *anyopaque) void {
    c.fa_device_close(context);
}
fn delayDefault(context: *anyopaque) i64 {
    return c.fa_device_output_delay_ns(context);
}
fn desktopRouteStable(context: *anyopaque) bool {
    return c.fa_device_desktop_route_stable(context);
}
fn routeGeneration(context: *anyopaque) u32 {
    return c.fa_device_route_generation(context);
}
fn setRouteWakeup(context: *anyopaque, wake: ?backend.RouteWake) void {
    c.fa_device_set_route_wakeup(context, wake);
}

test "C snapshot PCM preserves order without inventing speaker positions" {
    var raw: c.fa_output_pcm = std.mem.zeroes(c.fa_output_pcm);
    raw.sample_rate = 48_000;
    raw.channels = 6;
    raw.encoding = c.FA_ENCODING_F32;
    raw.channel_map[0..6].* = .{
        c.FA_CHANNEL_FL,  c.FA_CHANNEL_FR, c.FA_CHANNEL_FC,
        c.FA_CHANNEL_LFE, c.FA_CHANNEL_SL, c.FA_CHANNEL_SR,
    };
    const read = pcm(raw);
    try std.testing.expectEqual(backend.Encoding.f32, read.encoding);
    try std.testing.expectEqual(@as(u32, 48_000), read.sample_rate);
    try std.testing.expectEqualSlices(backend.Channel, &.{
        .front_left, .front_right, .front_center, .lfe, .side_left, .side_right,
    }, read.orderedMap().?);
    raw.channel_map[5] = 255;
    const unknown = pcm(raw);
    try std.testing.expectEqual(@as(u32, 6), unknown.channels);
    try std.testing.expect(unknown.orderedMap() == null);
}

test "automatic selection uses only explicitly verified non-headphone endpoint layouts" {
    var snapshot: backend.Formats = .{ .backend_stream = .{ .sample_rate = 48_000, .channels = 6 } };
    snapshot.backend_stream.channel_map[0..6].* = .{ .front_left, .front_right, .front_center, .lfe, .side_left, .side_right };
    try std.testing.expect(automaticRequest(&snapshot, 0) == null);
    snapshot.verified_endpoint = snapshot.backend_stream;
    try std.testing.expectEqual(@as(u32, 48_000), automaticRequest(&snapshot, 0).?.sample_rate);
    try std.testing.expectEqual(@as(usize, 6), automaticRequest(&snapshot, 0).?.channel_map.len);
    try std.testing.expectEqual(@as(u32, 44_100), automaticRequest(&snapshot, 44_100).?.sample_rate);
    snapshot.kind = .headphones;
    try std.testing.expect(automaticRequest(&snapshot, 0) == null);
    snapshot.kind = .speakers;
    snapshot.verified_endpoint.?.channel_map[0] = .unknown;
    try std.testing.expect(automaticRequest(&snapshot, 0) == null);
}
