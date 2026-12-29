pub const queue = @import("queue.zig");
pub const dsp = @import("nodes/dsp.zig");
pub const ring = @import("ring.zig");
pub const Decoder = @import("nodes/decoder.zig").Decoder;
pub const Engine = @import("engine.zig").Engine;
pub const Request = @import("engine.zig").Request;
pub const Cast = @import("cast.zig").Cast;
comptime {
    if (@import("builtin").target.abi.isAndroid()) _ = @import("jni.zig");
    if (@import("builtin").target.os.tag == .ios) {
        @export(&iosPauseAndQuiesce, .{ .name = "fa_ios_engine_pause_and_quiesce" });
        @export(&iosTransportStatus, .{ .name = "fa_ios_engine_transport_status_v1" });
        @export(&iosPresentedTransition, .{ .name = "fa_ios_engine_presented_transition_v1" });
        @export(&iosPausedSeekPoint, .{ .name = "fa_ios_engine_paused_seek_point_v1" });
        @export(&iosTransitionState, .{ .name = "fa_ios_engine_transition_state_v1" });
        @export(&iosWithdrawTransition, .{ .name = "fa_ios_engine_withdraw_transition_v1" });
        @export(&iosCancelVisualSpectrum, .{ .name = "fa_ios_engine_cancel_visual_spectrum_v1" });
        @export(&iosInstallSeparatorPair, .{ .name = "fa_ios_install_separator_pair", .visibility = .hidden });
        @export(&iosSeparatorGraphState, .{ .name = "fa_ios_separator_graph_state", .visibility = .hidden });
        @export(&iosSetVocalGain, .{ .name = "fa_ios_engine_set_vocal_gain_v1" });
        @export(&iosSetPitch, .{ .name = "fa_ios_engine_set_pitch_v1" });
        @export(&iosSetHeadphoneRoute, .{ .name = "fa_ios_set_verified_headphone_route", .visibility = .hidden });
        @export(&iosHeadphoneState, .{ .name = "fa_ios_headphone_graph_state", .visibility = .hidden });
        @export(&iosPrepareLocalSuccessor, .{ .name = "fa_ios_prepare_local_successor", .visibility = .hidden });
    }
}

fn iosPauseAndQuiesce(engine: *Engine) callconv(.c) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var request: Request = .{ .kind = .suspend_ios_output };
    return engine.submit(&request);
}
fn iosTransportStatus(engine: ?*Engine, output: ?*@import("engine.zig").IosTransportStatus) callconv(.c) bool {
    const target = output orelse return false;
    const instance = engine orelse return false;
    if (!instance.enterApi()) return false;
    defer instance.leaveApi();
    target.* = instance.iosTransportStatus() orelse return false;
    return true;
}

fn iosPresentedTransition(engine: ?*Engine, output: ?*@import("engine.zig").IosPresentedTransition) callconv(.c) bool {
    const target = output orelse return false;
    const instance = engine orelse return false;
    if (!instance.enterApi()) return false;
    defer instance.leaveApi();
    target.* = instance.iosPresentedTransition() orelse return false;
    return true;
}

fn iosPausedSeekPoint(engine: ?*Engine, output: ?*@import("engine.zig").IosPausedSeekPoint) callconv(.c) bool {
    const target = output orelse return false;
    const instance = engine orelse return false;
    if (!instance.enterApi()) return false;
    defer instance.leaveApi();
    target.* = instance.iosPausedSeekPoint() orelse return false;
    return true;
}

fn iosTransitionState(engine: ?*Engine, expected_media_revision: u64, transition_id: u64) callconv(.c) u32 {
    return iosTransitionControl(engine, expected_media_revision, transition_id, false);
}
fn iosWithdrawTransition(engine: ?*Engine, expected_media_revision: u64, transition_id: u64) callconv(.c) u32 {
    return iosTransitionControl(engine, expected_media_revision, transition_id, true);
}
fn iosTransitionControl(engine: ?*Engine, revision: u64, id: u64, withdraw: bool) u32 {
    const instance = engine orelse return 0;
    if (@import("engine_control.zig").inCallback() or !instance.enterApi()) return 0;
    defer instance.leaveApi();
    var request: Request = .{ .kind = .ios_transition_control, .media_revision = revision, .transition_id = id, .a = @intFromBool(withdraw) };
    return if (instance.submit(&request)) @intCast(request.b) else 0;
}

fn iosCancelVisualSpectrum(engine: ?*Engine) callconv(.c) bool {
    const instance = engine orelse return false;
    if (!instance.enterApi()) return false;
    defer instance.leaveApi();
    if (instance.headless) return false;
    instance.spectrum.visual.cancelRequest();
    return true;
}

const SeparatorModel = @import("nodes/separation.zig").Model;

fn iosInstallSeparatorPair(engine: ?*Engine, first: ?*const SeparatorModel, second: ?*const SeparatorModel) callconv(.c) u32 {
    const instance = engine orelse return 0;
    if (@import("engine_control.zig").inCallback() or !instance.enterApi()) return 0;
    defer instance.leaveApi();
    var request: Request = .{
        .kind = .ios_separator_pair,
        .separator_model = if (first) |model| model.* else null,
        .separator_incoming_model = if (second) |model| model.* else null,
    };
    const accepted = instance.submit(&request);
    return @as(u32, @intCast(request.b)) | (if (accepted) @as(u32, 4) else 0);
}

fn iosSeparatorGraphState(engine: ?*Engine) callconv(.c) u32 {
    const instance = engine orelse return 0;
    if (!instance.enterApi()) return 0;
    defer instance.leaveApi();
    if (instance.headless) return 0;
    const stereo = !instance.wide_active.load(.acquire);
    const authored = instance.current_authored_stem.load(.acquire);
    const bound = instance.ios_separator_bound.load(.acquire);
    const graph = instance.ios_separator_graph.load(.acquire);
    return (if (stereo) @as(u32, 2) else 0) |
        (if (bound) @as(u32, 4) else 0) |
        (if (bound and graph and stereo and !authored) @as(u32, 8) else 0) |
        (if (authored) @as(u32, 16) else 0);
}

fn iosSetVocalGain(engine: ?*Engine, gain: f32) callconv(.c) bool {
    const instance = engine orelse return false;
    if (!instance.enterApi()) return false;
    defer instance.leaveApi();
    if (instance.headless or (gain != 1 and (!instance.ios_separator_bound.load(.acquire) or
        instance.wide_active.load(.acquire) or instance.current_authored_stem.load(.acquire)))) return false;
    return instance.setStemGain(0, gain);
}

fn iosSetPitch(engine: ?*Engine, semitones: i32) callconv(.c) bool {
    const instance = engine orelse return false;
    if (!instance.enterApi()) return false;
    defer instance.leaveApi();
    if (instance.headless or (semitones != 0 and instance.current_authored_stem.load(.acquire))) return false;
    return instance.setSingPitch(semitones);
}

fn iosSetHeadphoneRoute(engine: ?*Engine, route: u32, epoch: u64) callconv(.c) bool {
    const instance = engine orelse return false;
    if (@import("engine_control.zig").inCallback() or !instance.enterApi()) return false;
    defer instance.leaveApi();
    var request: Request = .{ .kind = .ios_headphones, .a = route, .transition_id = epoch };
    return instance.submit(&request);
}
fn iosHeadphoneState(engine: ?*Engine) callconv(.c) u32 {
    const instance = engine orelse return 0;
    if (!instance.enterApi()) return 0;
    defer instance.leaveApi();
    return instance.iosHeadphoneRouteState();
}

export fn fa_abi_version() u32 {
    return 1;
}
export fn fa_engine_create(headless: bool) ?*Engine {
    const allocator = @import("std").heap.c_allocator;
    // Keep the fixed clock promised to manual-render C ABI clients.
    return Engine.createWithRate(allocator, headless, if (headless) @import("engine.zig").DefaultRate else 0) catch null;
}
export fn fa_engine_destroy(engine: ?*Engine) void {
    if (engine) |e| e.destroy();
}
export fn fa_engine_play(engine: *Engine, path: [*:0]const u8) bool {
    return fa_engine_play_path(engine, path, false);
}
export fn fa_engine_play_path(engine: *Engine, path: [*:0]const u8, paused: bool) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var request: Request = .{ .kind = .play_path, .path = @import("std").mem.span(path), .b = @intFromBool(paused) };
    return engine.submit(&request);
}
export fn fa_engine_play_source(engine: *Engine, source: ?*const @import("audio_source.zig").Source, seekable: bool, start_ms: u64, seek_ms: u64, duration_ms: u64, paused: bool) bool {
    return submitSource(engine, source, seekable, start_ms, seek_ms, duration_ms, paused, false);
}
export fn fa_engine_play_source_v2(engine: *Engine, source: ?*const @import("audio_source.zig").Source, seekable: bool, start_ms: u64, seek_ms: u64, duration_ms: u64, paused: bool) bool {
    return submitSource(engine, source, seekable, start_ms, seek_ms, duration_ms, paused, true);
}
fn submitSource(engine: *Engine, source: ?*const @import("audio_source.zig").Source, seekable: bool, start_ms: u64, seek_ms: u64, duration_ms: u64, paused: bool, retained: bool) bool {
    if (@import("engine_control.zig").inCallback() or !engine.enterApi()) return false;
    defer engine.leaveApi();
    const callbacks = (source orelse return false).*;
    if (!callbacks.valid()) return false;
    var r: Request = .{
        .kind = .play_source, .source = callbacks, .retained_source = retained,
        .a = @intFromBool(seekable), .b = @intFromBool(paused), .start_ms = start_ms,
        .seek_ms = seek_ms, .duration_ms = duration_ms,
    };
    return engine.submit(&r);
}
export fn fa_engine_state(engine: *Engine) u32 {
    if (!engine.enterApi()) return 0;
    defer engine.leaveApi();
    return engine.state.load(.acquire);
}
export fn fa_engine_prepare_source(engine: *Engine, source: ?*const @import("audio_source.zig").Source, seekable: bool, duration_ms: u64) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    const callbacks = (source orelse return false).*;
    if (!callbacks.valid()) return false;
    var request: Request = .{ .kind = .prepare_source, .source = callbacks, .a = @intFromBool(seekable), .duration_ms = duration_ms };
    return engine.submit(&request);
}
export fn fa_engine_prepare_transition_path(engine: *Engine, path: [*:0]const u8, id: u64, hints: ?*const [10]i32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    if (id == 0) return false;
    var request: Request = .{ .kind = .prepare_path, .path = @import("std").mem.span(path), .transition_id = id, .mix_hints = if (hints) |wire| wire.* else null };
    return engine.submit(&request);
}
export fn fa_engine_prepare_transition_source(engine: *Engine, source: ?*const @import("audio_source.zig").Source, seekable: bool, duration_ms: u64, id: u64, hints: ?*const [10]i32) bool {
    return submitTransitionSource(engine, source, seekable, duration_ms, id, hints, false, false);
}
export fn fa_engine_prepare_transition_source_v2(engine: *Engine, source: ?*const @import("audio_source.zig").Source, seekable: bool, duration_ms: u64, id: u64, hints: ?*const [10]i32) bool {
    return submitTransitionSource(engine, source, seekable, duration_ms, id, hints, true, false);
}
fn iosPrepareLocalSuccessor(engine: *Engine, source: ?*const @import("audio_source.zig").Source, id: u64, hints: ?*const [10]i32) callconv(.c) bool {
    return submitTransitionSource(engine, source, true, 0, id, hints, true, true);
}
fn submitTransitionSource(engine: *Engine, source: ?*const @import("audio_source.zig").Source, seekable: bool, duration_ms: u64, id: u64, hints: ?*const [10]i32, retained: bool, ios_local: bool) bool {
    if (@import("engine_control.zig").inCallback() or !engine.enterApi()) return false;
    defer engine.leaveApi();
    const callbacks = (source orelse return false).*;
    if (id == 0 or !callbacks.valid()) return false;
    var request: Request = .{
        .kind = .prepare_source,
        .source = callbacks,
        .retained_source = retained,
        .ios_local_source = ios_local,
        .a = @intFromBool(seekable),
        .duration_ms = duration_ms,
        .transition_id = id,
        .mix_hints = if (hints) |wire| wire.* else null,
    };
    return engine.submit(&request);
}
export fn fa_engine_cancel_prepared_transition(engine: *Engine, id: u64) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var request: Request = .{ .kind = .cancel_prepared, .transition_id = id };
    return engine.submit(&request) and request.b != 0;
}
export fn fa_engine_presented_transition(engine: *Engine) u64 {
    if (!engine.enterApi()) return 0;
    defer engine.leaveApi();
    return engine.presented_transition.load(.acquire);
}
export fn fa_engine_source_failed(engine: *Engine) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    return engine.source_failed.load(.acquire);
}
export fn fa_engine_pause(engine: *Engine, paused: bool) void {
    if (!engine.enterApi()) return;
    defer engine.leaveApi();
    engine.setPaused(paused);
}
export fn fa_engine_stop(engine: *Engine) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var request: Request = .{ .kind = .stop };
    return engine.submit(&request);
}
export fn fa_engine_seek(engine: *Engine, milliseconds: i64) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var request: Request = .{ .kind = .seek, .a = milliseconds };
    return engine.submit(&request);
}
export fn fa_engine_set_output_gain(engine: *Engine, gain: f32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    return engine.setOutputGain(gain);
}

export fn fa_engine_render(engine: *Engine, samples: [*]f32, frames: usize) void {
    const count = @import("std").math.mul(usize, frames, 2) catch return;
    engine.render(samples[0..count]);
}
export fn fa_engine_status(engine: *Engine, output: *@import("engine.zig").Status) void {
    if (!engine.enterApi()) {
        output.* = .{ .position_ms = 0, .duration_ms = 0, .paused = 1, .speed = 0, .generation = 0 };
        return;
    }
    defer engine.leaveApi();
    output.* = engine.status();
}
export fn fa_engine_presentation_clock(engine: *Engine, output: *@import("graph/clock.zig").Point) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    output.* = engine.presentationClock() orelse return false;
    return true;
}
export fn fa_engine_presented_overlap_v1(engine: *Engine, output: *@import("graph/clock.zig").OverlapPoint) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    output.* = engine.presentedOverlap() orelse return false;
    return true;
}
const HeadPose = @import("spatial/pose_session.zig");
extern "c" fn fa_apple_pose_available() bool;
extern "c" fn fa_apple_pose_start(*anyopaque, HeadPose.NativeSample) ?*anyopaque;
extern "c" fn fa_apple_pose_stop(*anyopaque) void;
const apple_pose: ?*const HeadPose.NativeBackend = if (@import("build_options").apple_head_motion) &.{
    .available = fa_apple_pose_available,
    .start = fa_apple_pose_start,
    .stop = fa_apple_pose_stop,
} else null;

const OutputWire = @import("output/wire.zig");
const OutputBackend = @import("output/backend.zig");

export fn fa_engine_output_info(engine: *Engine, output: ?*OutputWire.Info) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    const dst = output orelse return false;
    var formats: OutputBackend.Formats = undefined;
    var delay_ns: i64 = undefined;
    var generation: u32 = undefined;
    if (!engine.outputFormatsSnapshot(&formats, &delay_ns, &generation)) return false;
    dst.* = OutputWire.Info.from(&formats, delay_ns, generation);
    return true;
}
export fn fa_engine_set_output_layout(engine: *Engine, layout: u32, requested_rate: u32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    const choice = @import("std").enums.fromInt(OutputWire.Choice, layout) orelse return false;
    return engine.requestOutputRoute(OutputWire.namedRequest(choice, requested_rate) catch return false);
}
export fn fa_engine_set_output_channels(engine: *Engine, channel_map: ?[*]const u8, count: usize, requested_rate: u32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    const src = channel_map orelse return false;
    if (count == 0 or count > OutputBackend.max_output_channels) return false;
    var map: [OutputBackend.max_output_channels]OutputBackend.Channel = undefined;
    for (src[0..count], map[0..count]) |id, *channel|
        channel.* = @import("std").enums.fromInt(OutputBackend.Channel, id) orelse return false;
    return engine.requestOutputRoute(.{ .sample_rate = requested_rate, .channel_map = map[0..count] });
}
export fn fa_engine_set_headphone_hrir(engine: *Engine, bytes: ?[*]const u8, size: usize) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    if (size == 0) return engine.setHeadphoneHrir(null);
    if (size > 68 * 1024 * 1024) return false;
    const data = bytes orelse return false;
    return engine.setHeadphoneHrir(data[0..size]);
}
export fn fa_engine_desktop_headphones_v1(engine: *Engine, enabled: bool) bool {
    return engine.requestDesktopHeadphones(enabled);
}
export fn fa_engine_desktop_headphone_status_v1(engine: *Engine) u32 {
    if (!engine.enterApi()) return 0;
    defer engine.leaveApi();
    return engine.desktopHeadphoneStatus();
}
export fn fa_engine_set_room_tail_strength(engine: *Engine, strength: f32) void {
    if (!engine.enterApi()) return;
    defer engine.leaveApi();
    engine.setRoomTailStrength(strength);
}
export fn fa_engine_use_builtin_headphone_hrir(engine: *Engine) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    return engine.useBuiltinHeadphoneHrir();
}
export fn fa_engine_prepare_joc_asset(engine: *Engine, bytes: ?[*]const u8, size: usize) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    const data = bytes orelse return size == 0 and engine.prepareJocAsset(null);
    if (size != @import("decode/eac3_joc/tables.zig").packed_size) return false;
    return engine.prepareJocAsset(data[0..size]);
}
test "JOC coefficient C ABI rejects invalid input and permits explicit clearing" {
    const std = @import("std");
    const engine = try Engine.create(std.testing.allocator, true);
    defer engine.destroy();
    const bad: [@import("decode/eac3_joc/tables.zig").packed_size]u8 = @splat(0);
    try std.testing.expect(!fa_engine_prepare_joc_asset(engine, null, bad.len));
    try std.testing.expect(!fa_engine_prepare_joc_asset(engine, &bad, 0));
    try std.testing.expect(!fa_engine_prepare_joc_asset(engine, &bad, bad.len));
    try std.testing.expect(fa_engine_prepare_joc_asset(engine, null, 0));
}
test "output ABI rejects invalid layouts and never fabricates a headless device" {
    const std = @import("std");
    const engine = try Engine.create(std.testing.allocator, true);
    defer engine.destroy();
    var output: OutputWire.Info = .{};
    try std.testing.expect(!fa_engine_output_info(engine, &output));
    try std.testing.expect(!fa_engine_set_output_layout(engine, 999, 0));
    try std.testing.expect(!fa_engine_set_output_channels(engine, &.{255}, 1, 0));
    try std.testing.expect(!fa_engine_set_headphone_hrir(engine, null, 1));
}

export fn fa_engine_head_pose_monotonic_ns() u64 {
    return @import("nodes/decoder.zig").c.fa_monotonic_ns();
}
export fn fa_engine_head_pose_capabilities(engine: *const Engine) u32 {
    if (!engine.enterApi()) return 0;
    defer engine.leaveApi();
    return engine.head_pose.capabilities(fa_engine_head_pose_monotonic_ns(), apple_pose);
}
export fn fa_engine_head_pose_configure(engine: *Engine, route: u32, source: u32, calibration: ?*const HeadPose.AppleCalibration) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    const std = @import("std");
    const route_setting = std.enums.fromInt(HeadPose.Route, route) orelse return false;
    const source_setting = std.enums.fromInt(HeadPose.Source, source) orelse return false;
    if (@import("builtin").os.tag == .ios) {
        if (source_setting == .apple_headphones) return false;
        if (route_setting == .software_headphones and !engine.iosSoftwareHeadphoneTrusted()) return false;
    }
    return engine.head_pose.configure(
        route_setting,
        source_setting,
        if (calibration) |value| value.* else null,
        apple_pose,
    );
}
export fn fa_engine_head_pose_push(engine: *Engine, ns: u64, w: f32, x: f32, y: f32, z: f32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    return engine.head_pose.pushExternal(fa_engine_head_pose_monotonic_ns(), ns, .{ .w = w, .x = x, .y = y, .z = z });
}
export fn fa_engine_head_pose_recenter(engine: *Engine) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    return engine.head_pose.recenter(fa_engine_head_pose_monotonic_ns());
}
export fn fa_engine_head_pose_clear(engine: *Engine) void {
    if (!engine.enterApi()) return;
    defer engine.leaveApi();
    engine.head_pose.clear();
}
test "head pose C ABI uses a same-clock external provider and rejects system double spatialization" {
    const std = @import("std");
    const engine = try Engine.create(std.testing.allocator, true);
    defer engine.destroy();
    try std.testing.expect(fa_engine_head_pose_configure(engine, 2, 1, null));
    try std.testing.expect(fa_engine_head_pose_push(engine, fa_engine_head_pose_monotonic_ns(), 1, 0, 0, 0));
    try std.testing.expect(fa_engine_head_pose_capabilities(engine) & HeadPose.Capability.tracking_fresh != 0);
    try std.testing.expect(fa_engine_head_pose_recenter(engine));
    fa_engine_head_pose_clear(engine);
    try std.testing.expect(fa_engine_head_pose_capabilities(engine) & HeadPose.Capability.tracking_fresh == 0);
    try std.testing.expect(!fa_engine_head_pose_configure(engine, 1, 1, null));
    try std.testing.expect(!fa_engine_head_pose_push(engine, fa_engine_head_pose_monotonic_ns(), 1, 0, 0, 0));
}
export fn fa_engine_separator(engine: *Engine, model: ?*const @import("nodes/separation.zig").Model) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var request: Request = .{ .kind = .separator, .separator_model = if (model) |adapter| adapter.* else null };
    return engine.submit(&request);
}
export fn fa_engine_automix_separator(engine: *Engine, lane: u32, model: ?*const @import("nodes/separation.zig").Model) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    if (lane > 1) return false;
    var request: Request = .{ .kind = .separator, .a = lane, .b = 1, .separator_model = if (model) |m| m.* else null };
    return engine.submit(&request);
}
export fn fa_engine_sing_pitch(engine: *Engine, semitones: i32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    return engine.setSingPitch(semitones);
}
export fn fa_engine_stem_gain(engine: *Engine, stem: u32, gain: f32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    return engine.setStemGain(stem, gain);
}
// Optional telemetry ABI. Neither the device callback nor a foreign-model
// callback calls this control-worker query.
export fn fa_engine_separator_stats_v1(engine: *Engine, lane: u32, output: ?*@import("graph/async.zig").Stats) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    if (lane > 1 or output == null) return false;
    var request: Request = .{ .kind = .separator_stats, .a = lane, .separator_stats = output };
    return engine.submit(&request) and request.b != 0;
}
export fn fa_engine_processing_latency_ms(engine: *const Engine) u32 {
    if (!engine.enterApi()) return 0;
    defer engine.leaveApi();
    return engine.processingLatencyMs();
}
export fn fa_engine_mix_hints(engine: *Engine, hints: ?*const [8]i32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var request: Request = .{ .kind = .mix_hints, .mix_hints = if (hints) |wire| wire.* ++ [_]i32{ 0, 0 } else null };
    return engine.submit(&request);
}
export fn fa_engine_mix_plan(engine: *Engine, hints: ?*const [9]i32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var request: Request = .{ .kind = .mix_hints, .mix_hints = if (hints) |wire| wire.* ++ [_]i32{0} else null };
    return engine.submit(&request);
}
export fn fa_engine_mix_plan_v2(engine: *Engine, hints: ?*const [10]i32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var request: Request = .{ .kind = .mix_hints, .mix_hints = if (hints) |wire| wire.* else null };
    return engine.submit(&request);
}
/// Additive C ABI: linear output power, not microphone input or decoder lookahead.
export fn fa_engine_spectrum(engine: *Engine, output: *@import("nodes/spectrum.zig").Power) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    output.* = engine.presentedSpectrum();
    return output.sequence != 0;
}
export fn fa_engine_visual_spectrum(engine: *Engine, output: *@import("nodes/spectrum.zig").Power) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    output.* = engine.visualSpectrum();
    return output.sequence != 0;
}
export fn fa_engine_play_fd(engine: *Engine, fd: c_int) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .play_fd, .a = fd };
    return engine.submit(&r);
}
export fn fa_engine_add_path(engine: *Engine, path: [*:0]const u8) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .add_path, .path = @import("std").mem.span(path) };
    return engine.submit(&r);
}
export fn fa_engine_add_fd(engine: *Engine, fd: c_int) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .add_fd, .a = fd };
    return engine.submit(&r);
}
export fn fa_engine_clear_queue(engine: *Engine) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .clear };
    return engine.submit(&r);
}
export fn fa_engine_select(engine: *Engine, index: i32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .select, .a = index };
    return engine.submit(&r);
}
export fn fa_engine_queue_index(engine: *Engine) i32 {
    if (!engine.enterApi()) return -1;
    defer engine.leaveApi();
    return engine.index.load(.acquire);
}
export fn fa_engine_move(engine: *Engine, from: i32, to: i32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .move, .a = from, .b = to };
    return engine.submit(&r);
}
export fn fa_engine_next(engine: *Engine, previous: bool) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = if (previous) .previous else .next };
    return engine.submit(&r);
}
export fn fa_engine_mode(engine: *Engine, mode: u32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .mode, .a = mode };
    return engine.submit(&r);
}
export fn fa_engine_crossfade(engine: *Engine, ms: u32, soundstage: bool) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var duration: Request = .{ .kind = .crossfade, .a = ms };
    if (!engine.submit(&duration)) return false;
    var spatial: Request = .{ .kind = .soundstage, .a = @intFromBool(soundstage) };
    return engine.submit(&spatial);
}
export fn fa_engine_equalizer(engine: *Engine, settings: u32) void {
    if (!engine.enterApi()) return;
    defer engine.leaveApi();
    engine.setEqualizer(settings);
}
export fn fa_engine_album_replay_gain(engine: *Engine, album: bool) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .gain_mode, .a = @intFromBool(album) };
    return engine.submit(&r);
}
export fn fa_engine_replay_gain(engine: *Engine, enabled: bool) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .gain_enabled, .a = @intFromBool(enabled) };
    return engine.submit(&r);
}
export fn fa_engine_queue_gain(engine: *Engine, index: i32, db: f32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .gain, .a = index, .value = db };
    return engine.submit(&r);
}
export fn fa_engine_silence(engine: *Engine, enabled: bool, db: f32, min_ms: u32) bool {
    if (!engine.enterApi()) return false;
    defer engine.leaveApi();
    var r: Request = .{ .kind = .silence, .a = @intFromBool(enabled), .b = min_ms, .value = db };
    return engine.submit(&r);
}
export fn fa_engine_rms(engine: *Engine) f32 {
    if (!engine.enterApi()) return 0;
    defer engine.leaveApi();
    return engine.outputRms();
}
export fn fa_engine_error(engine: *Engine) [*:0]const u8 {
    if (!engine.enterApi()) return "EngineClosing";
    defer engine.leaveApi();
    const code = engine.last_error.load(.acquire);
    return if (code == 0) "" else @errorName(@errorFromInt(@as(u16, @intCast(code))));
}
test "FFmpeg resamples mono WAV to stereo and seeks" {
    const std = @import("std");
    var decoder = try Decoder.openPath(std.testing.allocator, "zig/fixtures/tone.wav", 48000, 2);
    defer decoder.deinit();
    var samples: usize = 0;
    var energy: f64 = 0;
    while (true) {
        const pcm = try decoder.read();
        if (pcm.len == 0) break;
        samples += pcm.len;
        for (pcm) |value| {
            try std.testing.expect(std.math.isFinite(value));
            energy += value * value;
        }
    }
    try std.testing.expectEqual(@as(usize, 96000), samples);
    try std.testing.expect(energy > 100);
    try decoder.seek(500);
    var remaining: usize = 0;
    while (true) {
        const pcm = try decoder.read();
        if (pcm.len == 0) break;
        remaining += pcm.len;
    }
    try std.testing.expect(remaining >= 47000 and remaining <= 49000);
}

test "headless playback, pause clock, seek and teardown" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const engine = try Engine.create(std.testing.allocator, true);
    defer engine.destroy();
    try std.testing.expect(fa_engine_play(engine, "zig/fixtures/tone.wav"));
    var buffer: [960]f32 = undefined;
    var energy: f64 = 0;
    for (0..30) |_| {
        c.fa_sleep_ms(2);
        engine.render(&buffer);
        for (buffer) |value| energy += value * value;
    }
    try std.testing.expect(energy > 10);
    try std.testing.expect(engine.status().position_ms > 0);
    engine.setPaused(true);
    for (0..20) |_| engine.render(&buffer);
    const paused_position = engine.status().position_ms;
    engine.render(&buffer);
    try std.testing.expectEqual(paused_position, engine.status().position_ms);
    for (buffer) |value| try std.testing.expectEqual(@as(f32, 0), value);
    try std.testing.expect(fa_engine_seek(engine, 700));
    engine.setPaused(false);
    for (0..20) |_| {
        c.fa_sleep_ms(2);
        engine.render(&buffer);
    }
    try std.testing.expect(engine.status().position_ms >= 700);
}

// Bell can change the transition mode in place, but pairs/unpairs separator
// models only across a fresh playback boundary. Exercise the exact C control
// sequence against real decoded PCM, both with and without an armed pair.
test "transition mode toggles preserve non-mixing PCM and presentation clock" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const sep = @import("nodes/separation.zig");
    const Pass = struct {
        fn infer(_: ?*anyopaque, _: *const [sep.input_size]f32, _: *[sep.output_size]f32, _: bool) callconv(.c) bool {
            // No TFLite is needed: at unity stems are not used by the dry output.
            return false;
        }
        fn close(_: ?*anyopaque) callconv(.c) void {}
        const model: sep.Model = .{ .context = null, .infer = infer, .close = close };
    };
    const Ready = struct {
        fn wait(e: *Engine, frames: usize) !void {
            const deadline = c.fa_monotonic_ns() + std.time.ns_per_s;
            while (c.fa_monotonic_ns() < deadline) {
                if (e.audible_scene.load(.acquire)) |scene| {
                    const pending_queue = &scene.consumer_primary.queue;
                    // This fixture fills each queued ordinary slot up to the
                    // configured block cap; require another slot for a lease
                    // that has already been partially consumed.
                    if (pending_queue.available() >= (frames + pending_queue.limits.max_frames - 1) / pending_queue.limits.max_frames + 1) return;
                } else if (e.output.available() >= frames) return;
                c.fa_sleep_ms(1);
            }
            return error.PlayerDidNotBuffer;
        }
    };
    for ([_]bool{ false, true }) |armed| {
        const engine = try Engine.create(std.testing.allocator, true);
        defer engine.destroy();
        if (armed) {
            try std.testing.expect(fa_engine_automix_separator(engine, 0, &Pass.model));
            try std.testing.expect(fa_engine_automix_separator(engine, 1, &Pass.model));
        }
        try std.testing.expect(fa_engine_crossfade(engine, 200, armed));
        try std.testing.expect(fa_engine_play(engine, "zig/fixtures/tone.wav"));
        var buffer: [960]f32 = undefined;
        for (0..130) |_| {
            try Ready.wait(engine, buffer.len / 2);
            engine.render(&buffer);
            if (engine.status().position_ms >= 100) break;
        }
        try std.testing.expect(engine.status().position_ms >= 100);
        const before = engine.presentationClock().?;
        try std.testing.expectEqual(armed, before.latency_frames != 0);
        const fixed_plan = engine.last_render_plan;
        var previous = before;
        for ([_]bool{ !armed, armed, !armed, armed }) |mode| {
            try std.testing.expect(fa_engine_crossfade(engine, if (mode) 250 else 200, mode));
            for (0..3) |_| {
                try Ready.wait(engine, buffer.len / 2);
                engine.render(&buffer);
                const point = engine.presentationClock().?;
                try std.testing.expectEqual(previous.generation, point.generation);
                try std.testing.expectEqual(previous.latency_frames, point.latency_frames);
                try std.testing.expectEqual(previous.graph_frame + buffer.len / 2, point.graph_frame);
                try std.testing.expectEqual(previous.media_time_us + 10_000, point.media_time_us);
                // With an armed pair no new separation graph may be
                // compiled. The no-model case can legally change ownership
                // between the Scene and Program while staying continuous.
                if (armed) try std.testing.expectEqual(fixed_plan, engine.last_render_plan);
                var energy: f64 = 0;
                for (buffer) |sample| energy += sample * sample;
                try std.testing.expect(energy > 0.1);
                previous = point;
            }
        }
    }
}

const TestSource = struct {
    bytes: []const u8,
    known_size: bool = false,
    blocked: bool = false,
    entered: @import("std").atomic.Value(bool) = .init(false),
    cancelled: @import("std").atomic.Value(u32) = .init(0),
    closed: @import("std").atomic.Value(u32) = .init(0),

    fn binding(self: *TestSource) @import("audio_source.zig").Source {
        return .{ .context = self, .read_at = read, .get_size = size, .cancel = cancel, .close = close };
    }
    fn read(context: ?*anyopaque, offset: i64, buffer: [*]u8, count: c_int) callconv(.c) c_int {
        const self: *TestSource = @ptrCast(@alignCast(context.?));
        self.entered.store(true, .release);
        while (self.blocked and self.cancelled.load(.acquire) == 0) @import("nodes/decoder.zig").c.fa_sleep_ms(1);
        if (self.cancelled.load(.acquire) != 0 or offset < 0) return -1;
        if (offset >= self.bytes.len) return 0;
        const start: usize = @intCast(offset);
        const length = @min(@as(usize, @intCast(count)), self.bytes.len - start);
        @memcpy(buffer[0..length], self.bytes[start..][0..length]);
        return @intCast(length);
    }
    fn size(context: ?*anyopaque) callconv(.c) i64 {
        const self: *TestSource = @ptrCast(@alignCast(context.?));
        return if (self.known_size) @intCast(self.bytes.len) else -1;
    }
    fn cancel(context: ?*anyopaque) callconv(.c) void {
        const self: *TestSource = @ptrCast(@alignCast(context.?));
        _ = self.cancelled.fetchAdd(1, .release);
    }
    fn close(context: ?*anyopaque) callconv(.c) void {
        const self: *TestSource = @ptrCast(@alignCast(context.?));
        _ = self.closed.fetchAdd(1, .release);
    }
};

test "source ABI cancels blocked probing on replacement and decodes an unknown-size stream" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const input = c.fopen("zig/fixtures/tone.wav", "rb") orelse return error.OpenFailed;
    defer _ = c.fclose(input);
    const bytes = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(bytes);
    const length = c.fread(bytes.ptr, 1, bytes.len, input);
    try std.testing.expect(length > 0 and length < bytes.len);
    var blocked: TestSource = .{ .bytes = "", .blocked = true };
    var sequential: TestSource = .{ .bytes = bytes[0..length] };
    const engine = fa_engine_create(true) orelse return error.EngineUnavailable;
    defer fa_engine_destroy(engine);
    var invalid = blocked.binding();
    invalid.read_at = null;
    try std.testing.expect(!fa_engine_play_source(engine, &invalid, false, 0, 0, 1000, false));
    try std.testing.expect(fa_engine_play_source(engine, &blocked.binding(), false, 0, 0, 1000, false));
    for (0..100) |_| {
        if (blocked.entered.load(.acquire)) break;
        c.fa_sleep_ms(1);
    }
    try std.testing.expect(blocked.entered.load(.acquire));
    fa_engine_pause(engine, true);
    try std.testing.expect(engine.status().paused != 0);
    try std.testing.expect(fa_engine_play_source(engine, &sequential.binding(), true, 4200, 0, 5200, false));
    try std.testing.expectEqual(@as(u32, 1), blocked.cancelled.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), blocked.closed.load(.acquire));
    var pcm: [960]f32 = undefined;
    var energy: f64 = 0;
    for (0..50) |_| {
        c.fa_sleep_ms(2);
        engine.render(&pcm);
        for (pcm) |value| energy += value * value;
        if (energy > 10) break;
    }
    try std.testing.expect(energy > 10);
    try std.testing.expect(engine.status().position_ms > 4200);
    try std.testing.expect(!fa_engine_source_failed(engine));
    try std.testing.expect(fa_engine_stop(engine));
    try std.testing.expectEqual(@as(u32, 1), sequential.closed.load(.acquire));

    var positioned: TestSource = .{ .bytes = sequential.bytes, .known_size = true };
    try std.testing.expect(fa_engine_play_source(engine, &positioned.binding(), true, 500, 500, 1000, false));
    for (0..50) |_| {
        c.fa_sleep_ms(2);
        engine.render(&pcm);
        if (engine.status().position_ms > 500) break;
    }
    try std.testing.expect(engine.status().position_ms > 500);
    try std.testing.expect(!fa_engine_source_failed(engine));
    try std.testing.expect(fa_engine_stop(engine));
    try std.testing.expectEqual(@as(u32, 1), positioned.closed.load(.acquire));
}

test "AutoMix stretches both tracks and promotes the prepared source" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const engine = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer engine.destroy();
    try std.testing.expect(fa_engine_crossfade(engine, 420, true));
    try std.testing.expect(fa_engine_play(engine, "zig/fixtures/tone.wav"));
    var pcm: [960]f32 = undefined;
    for (0..100) |_| {
        c.fa_sleep_ms(1);
        engine.render(&pcm);
        if (engine.status().position_ms > 40) break;
    }
    const generation = engine.status().generation;
    try std.testing.expect(fa_engine_mix_hints(engine, &.{ 12000, -1, 0, -1, 11600, -1, 0, 0 }));
    try std.testing.expect(fa_engine_add_path(engine, "zig/fixtures/tone.wav"));
    var last: u64 = 0;
    for (0..250) |_| {
        c.fa_sleep_ms(1);
        engine.render(&pcm);
        const status = engine.status();
        if (status.generation != generation) break;
        try std.testing.expect(status.position_ms >= last);
        last = status.position_ms;
    }
    try std.testing.expect(engine.status().generation != generation);
    try std.testing.expect(engine.status().position_ms > 250);
}

test "AutoMix promotes a repeat before EOF and keeps its consumed media position" {
    try verifyEarlyPromotion(false);
}

test "a missing separator preserves the explicit pickup and handoff instead of rewinding" {
    try verifyEarlyPromotion(true);
}

fn verifyEarlyPromotion(with_vocal_window: bool) !void {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const engine = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer engine.destroy();
    try std.testing.expect(fa_engine_crossfade(engine, 420, true));
    try std.testing.expect(fa_engine_play(engine, "zig/fixtures/tone.wav"));
    var pcm: [960]f32 = undefined;
    for (0..100) |_| {
        c.fa_sleep_ms(1);
        engine.render(&pcm);
        if (engine.status().position_ms > 40) break;
    }
    const generation = engine.status().generation;
    if (with_vocal_window) {
        try std.testing.expect(fa_engine_mix_plan_v2(engine, &.{ 0, -1, -3001, 450, 0, -1, 6500, 90, 720, 200000 }));
    } else {
        try std.testing.expect(fa_engine_mix_plan(engine, &.{ 0, -1, 0, 450, 0, -1, 0, 90, 720 }));
    }
    try std.testing.expect(fa_engine_add_path(engine, "zig/fixtures/tone.wav"));
    var last: u64 = 0;
    for (0..250) |_| {
        c.fa_sleep_ms(1);
        engine.render(&pcm);
        if (engine.status().generation != generation) break;
        last = engine.status().position_ms;
    }
    try std.testing.expect(engine.status().generation != generation);
    const position = engine.status().position_ms;
    if (last < 700 or last > 720 or position < 360 or position > 370) {
        std.debug.print("unexpected handoff: outgoing {d} ms, incoming {d} ms\n", .{ last, position });
        return error.UnexpectedHandoff;
    }
}

test "a previous queue index cannot acknowledge a newly prepared transition" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const engine = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer engine.destroy();
    const path = "zig/fixtures/tone.wav";
    try std.testing.expect(fa_engine_crossfade(engine, 320, true));
    try std.testing.expect(fa_engine_play(engine, path));
    try std.testing.expect(fa_engine_prepare_transition_path(engine, path, 11, &.{ 0, -1, 0, 450, 0, -1, 0, 0, 650, 0 }));
    var pcm: [960]f32 = undefined;
    for (0..160) |_| {
        c.fa_sleep_ms(1);
        engine.render(&pcm);
        if (fa_engine_presented_transition(engine) == 11) break;
    }
    try std.testing.expectEqual(@as(u64, 11), fa_engine_presented_transition(engine));
    try std.testing.expect(fa_engine_queue_index(engine) >= 0);
    try std.testing.expect(fa_engine_prepare_transition_path(engine, path, 22, &.{ 0, -1, 0, 650, 0, -1, 0, 0, 870, 0 }));
    try std.testing.expect(fa_engine_queue_index(engine) >= 0);
    try std.testing.expectEqual(@as(u64, 11), fa_engine_presented_transition(engine));
    try std.testing.expect(!fa_engine_cancel_prepared_transition(engine, 11));
    for (0..160) |_| {
        c.fa_sleep_ms(1);
        engine.render(&pcm);
        if (fa_engine_presented_transition(engine) == 22) break;
        try std.testing.expectEqual(@as(u64, 11), fa_engine_presented_transition(engine));
    }
    try std.testing.expectEqual(@as(u64, 22), fa_engine_presented_transition(engine));
    try std.testing.expect(fa_engine_prepare_transition_path(engine, path, 33, null));
    try std.testing.expect(fa_engine_cancel_prepared_transition(engine, 33));
    for (0..160) |_| {
        c.fa_sleep_ms(1);
        engine.render(&pcm);
        try std.testing.expectEqual(@as(u64, 22), fa_engine_presented_transition(engine));
    }
}

test "crossfade prepares a source asynchronously and promotes it with its consumed position" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const input = c.fopen("zig/fixtures/tone.wav", "rb") orelse return error.OpenFailed;
    defer _ = c.fclose(input);
    const bytes = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(bytes);
    const length = c.fread(bytes.ptr, 1, bytes.len, input);
    try std.testing.expect(length > 0 and length < bytes.len);
    var blocked: TestSource = .{ .bytes = "", .blocked = true };
    var following: TestSource = .{ .bytes = bytes[0..length] };
    const engine = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer engine.destroy();
    var fade: Request = .{ .kind = .crossfade, .a = 200 };
    try std.testing.expect(engine.submit(&fade));
    try std.testing.expect(fa_engine_play(engine, "zig/fixtures/tone.wav"));
    try std.testing.expect(fa_engine_prepare_source(engine, &blocked.binding(), false, 1000));
    for (0..100) |_| {
        if (blocked.entered.load(.acquire)) break;
        c.fa_sleep_ms(1);
    }
    try std.testing.expect(blocked.entered.load(.acquire));
    try std.testing.expect(fa_engine_clear_queue(engine));
    try std.testing.expectEqual(@as(u32, 1), blocked.closed.load(.acquire));
    try std.testing.expect(fa_engine_prepare_source(engine, &following.binding(), false, 1000));
    const first_generation = engine.status().generation;
    var pcm: [960]f32 = undefined;
    for (0..400) |_| {
        c.fa_sleep_ms(2);
        engine.render(&pcm);
        if (engine.status().generation != first_generation) break;
    }
    try std.testing.expect(engine.status().generation != first_generation);
    try std.testing.expect(engine.status().position_ms >= 190);
    try std.testing.expectEqual(@as(i32, 0), engine.index.load(.acquire));
    try std.testing.expect(fa_engine_stop(engine));
    try std.testing.expectEqual(@as(u32, 1), following.closed.load(.acquire));
}

test "cast remux produces decodable Matroska at requested position" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const input = c.fopen("zig/fixtures/tone.wav", "rb") orelse return error.OpenFailed;
    defer _ = c.fclose(input);
    const output = c.tmpfile() orelse return error.OpenFailed;
    defer _ = c.fclose(output);
    const fd = struct {
        extern "c" fn _fileno(*c.FILE) c_int;
        extern "c" fn fileno(*c.FILE) c_int;
        fn get(file: *c.FILE) c_int {
            return if (@import("builtin").os.tag == .windows) _fileno(file) else fileno(file);
        }
    };
    var cast = try Cast.open(std.testing.allocator, fd.get(input), fd.get(output), 500);
    defer cast.deinit();
    try std.testing.expect(cast.seek(250));
    try cast.pump();
    c.rewind(output);
    var decoded = try Decoder.openFd(std.testing.allocator, fd.get(output), 48000, 2);
    defer decoded.deinit();
    var count: usize = 0;
    while (true) {
        const pcm = try decoded.read();
        if (pcm.len == 0) break;
        count += pcm.len;
    }
    try std.testing.expect(count >= 71000 and count <= 75000);
}

test "48k stereo loudness agrees with FFmpeg ebur128 reference" {
    const std = @import("std");
    var source = try Decoder.openPath(std.testing.allocator, "zig/fixtures/tone.wav", 48000, 2);
    defer source.deinit();
    var analyzer = @import("loudness.zig").Analyzer.init(std.testing.allocator);
    defer analyzer.deinit();
    while (true) {
        const pcm = try source.read();
        if (pcm.len == 0) break;
        try analyzer.add(pcm);
    }
    // FFmpeg 8.1 aformat=flt:48000:stereo,ebur128 reports -15.7 LUFS.
    try std.testing.expectApproxEqAbs(@as(f64, -15.7), @import("loudness.zig").Analyzer.integrated(analyzer.blocks.items).?, 0.1);
}

test "seek remains available after decoder reaches EOF ahead of playback" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const e = try Engine.create(std.testing.allocator, true);
    defer e.destroy();
    try std.testing.expect(fa_engine_play(e, "zig/fixtures/tone.wav"));
    var pcm: [960]f32 = undefined;
    const deadline = c.fa_monotonic_ns() + 4 * std.time.ns_per_s;
    var decoded_ahead = false;
    while (c.fa_monotonic_ns() < deadline) {
        if (e.audible_scene.load(.acquire)) |scene| {
            const primary = scene.consumer_primary;
            if (primary.lane.producer_finished.load(.acquire) and primary.queue.available() != 0) {
                decoded_ahead = true;
                break;
            }
        }
        e.render(pcm[0..256]);
        c.fa_sleep_ms(1);
    }
    try std.testing.expect(decoded_ahead);
    try std.testing.expect(fa_engine_seek(e, 100));
    for (0..5) |_| {
        c.fa_sleep_ms(2);
        e.render(&pcm);
    }
    try std.testing.expect(e.status().position_ms >= 100 and e.status().position_ms < 200);
}

test "decode worker parks idle and refills on callback demand without a timer" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const e = try Engine.create(std.testing.allocator, true);
    defer e.destroy();
    for (0..200) |_| {
        if (e.work_ready.parked.load(.acquire)) break;
        c.fa_sleep_ms(1);
    }
    try std.testing.expect(e.work_ready.parked.load(.acquire));
    const idle = e.work_ready.ticket();
    c.fa_sleep_ms(15);
    try std.testing.expectEqual(idle, e.work_ready.ticket());
    try std.testing.expect(e.work_ready.parked.load(.acquire));

    try std.testing.expect(fa_engine_play(e, "zig/fixtures/tone.wav"));
    const scene = e.audible_scene.load(.acquire) orelse return error.ExpectedConventionalScene;
    const pending_queue = &scene.consumer_primary.queue;
    for (0..500) |_| {
        if (pending_queue.available() == pending_queue.capacity() and e.work_ready.parked.load(.acquire)) break;
        c.fa_sleep_ms(1);
    }
    try std.testing.expectEqual(pending_queue.capacity(), pending_queue.available());
    try std.testing.expect(e.work_ready.parked.load(.acquire));
    const ticket = e.work_ready.ticket();
    const read_before = pending_queue.read.load(.acquire);
    var samples: [2048]f32 = undefined;
    e.render(&samples);
    try std.testing.expect(e.status().position_ms > 0);
    try std.testing.expect(pending_queue.read.load(.acquire) > read_before);
    for (0..500) |_| {
        if (pending_queue.available() == pending_queue.capacity()) break;
        c.fa_sleep_ms(1);
    }
    try std.testing.expectEqual(pending_queue.capacity(), pending_queue.available());
    try std.testing.expect(e.work_ready.ticket() != ticket);
    try std.testing.expect(fa_engine_stop(e));
}

test {
    _ = @import("decode/iamf/decoder.zig");
    _ = @import("decode/iamf/gain.zig");
}

test "C room strength survives route selection and wet history resets at media discontinuities" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const state = struct {
        fn age(engine: *const Engine) usize {
            var age_max: usize = 0;
            for (engine.headphone.?.program_state.lanes) |entry|
                if (entry.track.room_tail) |tail| {
                    age_max = @max(age_max, tail.age);
                };
            return age_max;
        }
    };
    const e = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer e.destroy();
    // This case targets the compiled Program effect lane; default Scene
    // route authorization and capture are exercised separately.
    var fade: @import("engine.zig").Request = .{ .kind = .crossfade, .a = 100 };
    var soundstage: @import("engine.zig").Request = .{ .kind = .soundstage, .a = 1 };
    try std.testing.expect(e.submit(&fade) and e.submit(&soundstage));
    fa_engine_set_room_tail_strength(e, 1);
    try std.testing.expect(e.headphone == null);
    try std.testing.expect(e.head_pose.configure(.software_headphones, .fixed, null, null));
    try std.testing.expect(fa_engine_use_builtin_headphone_hrir(e));
    try std.testing.expect(fa_engine_play(e, "zig/fixtures/tone.wav"));
    const timeout = c.fa_monotonic_ns() + std.time.ns_per_s;
    while (e.output.available() < 2048 and c.fa_monotonic_ns() < timeout) c.fa_sleep_ms(1);
    try std.testing.expect(e.output.available() >= 2048);
    var pcm: [4096]f32 = undefined;
    e.renderDevice(&pcm);
    try std.testing.expectEqual(2048, state.age(e));
    try std.testing.expect(fa_engine_seek(e, 100));
    const seek_ready = c.fa_monotonic_ns() + std.time.ns_per_s;
    while (e.output.available() < 128 and c.fa_monotonic_ns() < seek_ready) c.fa_sleep_ms(1);
    try std.testing.expect(e.output.available() >= 128);
    e.renderDevice(pcm[0..256]);
    try std.testing.expectEqual(128, state.age(e));
    try std.testing.expect(e.head_pose.configure(.system_spatialized, .fixed, null, null));
    e.renderDevice(pcm[0..256]);
    // A dry route may keep an inactive preallocated renderer but must not
    // excite it. After processing a dry interval, re-entry starts fresh.
    try std.testing.expect(state.age(e) <= 128);
    try std.testing.expect(e.head_pose.configure(.software_headphones, .fixed, null, null));
    e.renderDevice(pcm[0..256]);
    try std.testing.expectEqual(@as(usize, 128), state.age(e));
}

test "AutoMix promotes an object stream through the callback source ABI" {
    const std = @import("std");
    const c = @import("nodes/decoder.zig").c;
    const env = struct {
        extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;
    };
    const path = env.getenv("FA_OBJECT_MUSIC") orelse return error.SkipZigTest;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, std.mem.span(path), std.testing.allocator, .limited(128 << 20));
    defer std.testing.allocator.free(bytes);
    var stream: TestSource = .{ .bytes = bytes, .known_size = true };
    const engine = try Engine.createWithRate(std.testing.allocator, true, 48000);
    defer engine.destroy();
    try std.testing.expect(fa_engine_crossfade(engine, 350, true));
    try std.testing.expect(fa_engine_play(engine, "zig/fixtures/tone.wav"));
    try std.testing.expect(fa_engine_prepare_source(engine, &stream.binding(), true, 0));
    const generation = engine.status().generation;
    var output: [960]f32 = undefined;
    const deadline = c.fa_monotonic_ns() + 8 * std.time.ns_per_s;
    while (c.fa_monotonic_ns() < deadline) {
        c.fa_sleep_ms(10);
        engine.render(&output);
        if (engine.status().generation != generation and engine.status().position_ms > 500) break;
    }
    try std.testing.expect(engine.status().generation != generation);
    try std.testing.expect(engine.status().position_ms > 500);
    try std.testing.expect(engine.scene_signal.load(.acquire) == .objects);
    try std.testing.expect(engine.executed_span_ms.load(.monotonic) > 0);
}
