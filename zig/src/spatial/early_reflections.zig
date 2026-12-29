const std = @import("std");
const hrtf = @import("hrtf.zig");
pub const EarlyReflectionRenderer = @import("reflection_renderer.zig").EarlyReflectionRenderer;
pub const Source = @import("reflection_renderer.zig").Source;
// Source-compatible entry point for the soundfield decoder.
pub const Early = EarlyReflectionRenderer;

test "image sources remain causal and bounded across both reflection orders" {
    const a = std.testing.allocator;
    var bank = try hrtf.Bank.builtin(a, 48_000);
    defer bank.deinit(a);
    var early = try Early.init(a, &bank, 128);
    defer early.deinit(a);
    var emitter: Source = .{};
    var output: [4096]hrtf.Stereo = @splat(.{ 0, 0 });
    early.emit(&emitter, .{ 1, 0, 0 }, &.{1}, 0);
    for (0..32) |i| early.receive(.identity, output[i * 128 ..][0..128]);

    // Listener and source are at floor height in room-local coordinates.
    // Floor at z=-1.35 has the nearest first image at (1,0,-2.70).
    // The 4-point interpolation kernel starts one sample before floor(delay).
    const direct: f64 = 1;
    const floor_length: f64 = @sqrt(1.0 + 2.7 * 2.7);
    const first: usize = @as(usize, @intFromFloat((floor_length - direct) * 48_000 / 343)) - 1;
    for (output[0..first]) |pair| try std.testing.expectEqual(hrtf.Stereo{ 0, 0 }, pair);
    var onset: f64 = 0;
    for (output[first..][0..100]) |pair| onset += pair[0] * pair[0] + pair[1] * pair[1];
    try std.testing.expect(onset > 0.0000001);

    // The X-parallel second images are at -11.4m and +13.4m.
    // No first image, HRTF tail or material kernel can reach this interval.
    var later: f64 = 0;
    for (output[1440..1900]) |pair| later += pair[0] * pair[0] + pair[1] * pair[1];
    try std.testing.expect(later > 0.0000001);
    var energy: f64 = 0;
    for (output) |pair| for (pair) |sample| {
        try std.testing.expect(std.math.isFinite(sample));
        energy += sample * sample;
    };
    try std.testing.expect(energy < 0.25);
    for (output[early.effectTailFrames() + 1 ..]) |pair| try std.testing.expectEqual(hrtf.Stereo{ 0, 0 }, pair);

    early.emit(&emitter, .{ 1, 0, 0 }, &.{1}, 0);
    early.reset(); // pending and in-flight reflections must not follow a seek.
    const direct_output: hrtf.Stereo = .{ 0.25, -0.125 };
    @memset(&output, direct_output);
    for (0..32) |i| early.receive(.identity, output[i * 128 ..][0..128]);
    for (output) |pair| try std.testing.expectEqual(direct_output, pair);
}
