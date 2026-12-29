const std = @import("std");
const hrtf = @import("hrtf.zig");
const head_pose = @import("head_pose.zig");
const reflections = @import("early_reflections.zig");

pub const max_order: u8 = 1;
pub const max_block_frames = 4096;
pub const max_hrir_taps = 512;
const axes: [6][3]f32 = .{
    .{ 1, 0, 0 }, .{ -1, 0, 0 },
    .{ 0, 1, 0 }, .{ 0, -1, 0 },
    .{ 0, 0, 1 }, .{ 0, 0, -1 },
};

fn direction(v: [3]f32) hrtf.Direction {
    return .{ .x = v[0], .y = v[1], .z = v[2] };
}

fn validateBank(bank: *const hrtf.Bank, rate: u32) !void {
    if (bank.sample_rate != rate or rate == 0) return error.HrirSampleRateMismatch;
    const tap_limit = if (bank.model == .spherical_head) hrtf.max_analytic_taps else max_hrir_taps;
    if (bank.taps == 0 or bank.taps > tap_limit) return error.UnsupportedHrirLength;
    if (bank.model == .spherical_head) return;
    if (bank.model == .measured_grid) {
        if (bank.impulse.len != bank.directionCount() * bank.taps) return error.InvalidHrirBank;
        return; // A complete grid including both poles.
    }
    if (bank.directions.len < axes.len or bank.directions.len > 65_536 or
        bank.impulse.len != bank.directions.len * bank.taps) return error.InvalidHrirBank;
    for (bank.impulse) |pair| {
        if (!std.math.isFinite(pair[0]) or !std.math.isFinite(pair[1])) return error.InvalidHrirBank;
    }
    var covered: [axes.len]bool = @splat(false);
    for (bank.directions) |d| {
        const squared = d.x * d.x + d.y * d.y + d.z * d.z;
        if (!std.math.isFinite(squared) or @abs(squared - 1) > 0.0001) return error.InvalidHrirBank;
        // A nearest measurement within a 45-degree cone of every virtual
        // direction guards against extrapolating into an unmeasured hemisphere.
        // This checks sampling coverage, not perceptual quality.
        for (axes, &covered) |axis, *ok| {
            if (axis[0] * d.x + axis[1] * d.y + axis[2] * d.z > @sqrt(0.5)) ok.* = true;
        }
    }
    for (covered) |ok| if (!ok) return error.InsufficientHrirCoverage;
}

fn finite(value: f32) f64 {
    return if (std.math.isFinite(value)) value else 0;
}

/// Fixed first-order binaural decoder for planar ACN/SN3D [W,Y,Z,X].
/// The six unit coordinate axes form an equal-weight octahedral spherical
/// 3-design: their mean direction is zero and mean outer product is I/3.
/// Thus angular inner products through order 1 are integrated exactly for
/// the SN3D basis, whose degree-1 mean-square is 1/3. Each virtual speaker
/// gets [W + 3 dot(V,d)]/6, where V=(X,Y,Z) and d is the speaker direction.
/// This projects the selected HRTF onto degree 0 and 1 by six-point
/// quadrature; it is not exact for arbitrary high-degree variation.
/// All six feeds use directional filters, never a stereo
/// fold-down. Degree 0 uses only W/6. No HOA order >=2 is claimed.
pub const Binaural = struct {
    order: u8,
    firs: [axes.len]hrtf.Fir,
    mono: []f32,
    early: ?reflections.Early = null,
    early_sources: [axes.len]reflections.Source = @splat(.{}),

    /// Allocate and interpolate filters on the control thread. The immutable
    /// bank must outlive the decoder. Longer impulse banks are explicitly
    /// unsupported by this direct-convolution baseline.
    pub fn init(a: std.mem.Allocator, order: u8, bank: *const hrtf.Bank, rate: u32, max_frames: usize) !Binaural {
        if (order > max_order) return error.UnsupportedOrder;
        if (max_frames == 0 or max_frames > max_block_frames) return error.InvalidBlock;
        try validateBank(bank, rate);
        const mono = try a.alloc(f32, max_frames);
        errdefer a.free(mono);
        var firs: [axes.len]hrtf.Fir = undefined;
        var initialized: usize = 0;
        errdefer for (firs[0..initialized]) |*fir| fir.deinit(a);
        for (axes, &firs) |axis, *fir| {
            fir.* = try hrtf.Fir.init(a, bank, rate, direction(axis), 0);
            initialized += 1;
        }
        const early = if (bank.model == .measured_grid) try reflections.Early.init(a, bank, max_frames) else null;
        return .{ .order = order, .firs = firs, .mono = mono, .early = early };
    }

    pub fn deinit(self: *Binaural, a: std.mem.Allocator) void {
        for (&self.firs) |*fir| fir.deinit(a);
        if (self.early) |*early| early.deinit(a);
        a.free(self.mono);
        self.* = undefined;
    }

    /// Drop convolution history on seek/discontinuity. Direct FIR adds no
    /// lookahead; the filter taps themselves retain interaural arrival times.
    pub fn effectTailFrames(self: *const Binaural) usize {
        const direct = self.firs[0].bank.taps -| 1;
        if (self.early) |*early| return @max(direct, early.effectTailFrames());
        return direct;
    }

    pub fn reset(self: *Binaural) void {
        for (&self.firs) |*fir| fir.reset();
        if (self.early) |*early| early.reset();
    }

    /// Overwrite stereo output, with one head pose per block. A head-local
    /// virtual direction rotated by head_to_world and dotted into the world
    /// XYZ moment is equivalent to evaluating the inverse-rotated soundfield.
    /// HRTFs remain fixed in head coordinates. Caller samples/smooths pose as
    /// needed and serializes use of this state. Output must not alias inputs.
    /// No allocation, locking, blocking, or filter search in this call.
    pub fn process(self: *Binaural, planes: []const []const f32, output: []hrtf.Stereo, head_to_world: head_pose.Quaternion) !void {
        const n: usize = if (self.order == 0) 1 else 4;
        if (planes.len != n or output.len > self.mono.len) return error.InvalidBlock;
        for (planes) |plane| {
            if (plane.len != output.len) return error.InvalidBlock;
        }
        const pose = head_to_world.normalized() orelse return error.InvalidHeadPose;
        @memset(output, .{ 0, 0 });
        const mono = self.mono[0..output.len];
        const limit: f64 = std.math.floatMax(f32);
        for (axes, &self.firs) |axis, *fir| {
            const world = pose.rotate(axis);
            for (mono, 0..) |*dst, i| {
                const w = finite(planes[0][i]) / 6.0;
                const projected = if (n == 1) 0 else (world[0] * finite(planes[3][i]) + world[1] * finite(planes[1][i]) + world[2] * finite(planes[2][i])) * 0.5;
                dst.* = @floatCast(std.math.clamp(w + projected, -limit, limit));
            }
            _ = fir.processAdd(mono, output);
        }
        if (self.early) |*early| {
            // Fixed world-axis projection drives room excitation independently
            // of the listener rotation used for the six direct headphone FIRs.
            for (axes, &self.early_sources, 0..) |axis, *source, i_axis| {
                source.refresh_slot = @intCast(i_axis);
                for (mono, 0..) |*dst, i| {
                    const w = finite(planes[0][i]) / 6.0;
                    const moment = if (n == 1) 0 else (axis[0] * finite(planes[3][i]) + axis[1] * finite(planes[1][i]) + axis[2] * finite(planes[2][i])) * 0.5;
                    dst.* = @floatCast(std.math.clamp(w + moment, -limit, limit));
                }
                early.emit(source, .{ axis[0], axis[1], axis[2] }, mono, 0);
            }
            const world_to_head = pose.conjugate();
            var offset: usize = 0;
            while (offset < output.len) : (offset += 128) {
                early.receive(world_to_head, output[offset..][0..@min(128, output.len - offset)]);
            }
        }
    }
};

const test_dirs: [axes.len]hrtf.Direction = axis_table: {
    var dirs: [axes.len]hrtf.Direction = undefined;
    for (axes, &dirs) |axis, *dir| dir.* = direction(axis);
    break :axis_table dirs;
};

// Distinct synthetic two-tap L/R measurements with a directional component.
// The FOA result is analytically known without using the implementation's
// convolution or its matrix math as reference.
const test_taps = [_]hrtf.Stereo{
    .{ 3, 1 },  .{ 1, -1 }, .{ -1, 2 },  .{ -1, 1 },
    .{ 5, -3 }, .{ 3, -1 }, .{ 1, 1 },   .{ 1, 1 },
    .{ 1, 4 },  .{ -1, 0 }, .{ -1, -5 }, .{ 1, 0 },
};
const test_bank: hrtf.Bank = .{
    .sample_rate = 48_000,
    .taps = 2,
    .directions = &test_dirs,
    .impulse = &test_taps,
};

fn expectStereo(want: hrtf.Stereo, got: hrtf.Stereo) !void {
    try std.testing.expectApproxEqAbs(want[0], got[0], 0.00001);
    try std.testing.expectApproxEqAbs(want[1], got[1], 0.00001);
}

test "omni impulse reproduces the spherical average and retains cross-block tail" {
    var decoder = try Binaural.init(std.testing.allocator, 0, &test_bank, 48_000, 8);
    defer decoder.deinit(std.testing.allocator);
    var out: [1]hrtf.Stereo = undefined;
    try decoder.process(&.{&.{1}}, &out, head_pose.Quaternion.identity);
    try expectStereo(.{ 8.0 / 6.0, 0 }, out[0]);
    try decoder.process(&.{&.{0}}, &out, head_pose.Quaternion.identity);
    try expectStereo(.{ 4.0 / 6.0, 0 }, out[0]);
    try decoder.process(&.{&.{1}}, &out, head_pose.Quaternion.identity);
    decoder.reset();
    try decoder.process(&.{&.{0}}, &out, head_pose.Quaternion.identity);
    try expectStereo(.{ 0, 0 }, out[0]);
}

test "ACN W Y Z X directional basis reproduces half the matching HRIR pair difference" {
    var decoder = try Binaural.init(std.testing.allocator, 1, &test_bank, 48_000, 8);
    defer decoder.deinit(std.testing.allocator);
    var out: [2]hrtf.Stereo = undefined;
    const zero: []const f32 = &.{ 0, 0 };
    const impulse: []const f32 = &.{ 1, 0 };
    try decoder.process(&.{ zero, impulse, zero, zero }, &out, head_pose.Quaternion.identity);
    try expectStereo(.{ 2, -2 }, out[0]);
    try expectStereo(.{ 1, -1 }, out[1]);
    decoder.reset();
    try decoder.process(&.{ zero, zero, impulse, zero }, &out, head_pose.Quaternion.identity);
    try expectStereo(.{ 1, 4.5 }, out[0]);
    try expectStereo(.{ -1, 0 }, out[1]);
}

test "head yaw maps world-front first-order moment onto listener-right" {
    var decoder = try Binaural.init(std.testing.allocator, 1, &test_bank, 48_000, 8);
    defer decoder.deinit(std.testing.allocator);
    var out: [2]hrtf.Stereo = undefined;
    const zero: []const f32 = &.{ 0, 0 };
    const impulse: []const f32 = &.{ 1, 0 };
    try decoder.process(&.{ zero, zero, zero, impulse }, &out, head_pose.Quaternion.identity);
    try expectStereo(.{ 2, -0.5 }, out[0]);
    try expectStereo(.{ 1, -1 }, out[1]);
    decoder.reset();
    const t: f32 = @sqrt(0.5);
    try decoder.process(&.{ zero, zero, zero, impulse }, &out, .{ .w = t, .x = 0, .y = 0, .z = t });
    try expectStereo(.{ -2, 2 }, out[0]);
    try expectStereo(.{ -1, 1 }, out[1]);
}

test "higher order, rate mismatch, unmeasured pole, invalid pose and malformed planes are rejected" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedOrder, Binaural.init(a, 2, &test_bank, 48_000, 8));
    try std.testing.expectError(error.HrirSampleRateMismatch, Binaural.init(a, 1, &test_bank, 44_100, 8));
    var coverage_bank = test_bank;
    var dirs = test_dirs;
    dirs[5] = dirs[4];
    coverage_bank.directions = &dirs;
    try std.testing.expectError(error.InsufficientHrirCoverage, Binaural.init(a, 1, &coverage_bank, 48_000, 8));

    var decoder = try Binaural.init(a, 0, &test_bank, 48_000, 1);
    defer decoder.deinit(a);
    var out = [_]hrtf.Stereo{.{ 4, 5 }};
    try std.testing.expectError(error.InvalidBlock, decoder.process(&.{&.{}}, &out, head_pose.Quaternion.identity));
    try std.testing.expectError(error.InvalidHeadPose, decoder.process(&.{&.{1}}, &out, .{ .w = 0, .x = 0, .y = 0, .z = 0 }));
    try expectStereo(.{ 4, 5 }, out[0]);
}

test "asset-free HRTF covers the six world-locked first-order decoder axes" {
    const a = std.testing.allocator;
    for ([_]u32{ 8_000, 44_100, 48_000, 96_000, 384_000 }) |rate| {
        var bank = try hrtf.Bank.analytic(rate);
        defer bank.deinit(a);
        var decoder = try Binaural.init(a, 1, &bank, rate, hrtf.max_analytic_taps);
        defer decoder.deinit(a);
        var storage: [hrtf.max_analytic_taps]hrtf.Stereo = undefined;
        const out = storage[0..bank.taps];
        const zeros: [hrtf.max_analytic_taps]f32 = @splat(0);
        var impulse = zeros;
        impulse[0] = 1;
        const z = zeros[0..out.len];
        const i = impulse[0..out.len];

        // Lateral moment in ACN order [W,Y,Z,X]. Near side is immediate;
        // the contralateral contribution is delayed. The lateral axis
        // is uncolored by the median-plane spectral correction.
        try decoder.process(&.{ z, i, z, z }, out, .identity);
        try expectStereo(.{ 0.5, -0.5 }, out[0]);
        var dc: hrtf.Stereo = .{ 0, 0 };
        for (out) |pair| {
            try std.testing.expectApproxEqAbs(pair[0], -pair[1], 0.00001);
            dc[0] += pair[0];
            dc[1] += pair[1];
        }
        try expectStereo(.{ 0, 0 }, dc); // both virtual sides have unity DC

        // Rotate the source onto the median plane: only the pinna can
        // distinguish front from rear. The result is now the same in both
        // ears and has a nonzero tail when the notch fits the passband.
        decoder.reset();
        const half = @sqrt(@as(f32, 0.5));
        const turn: head_pose.Quaternion = .{ .w = half, .x = 0, .y = 0, .z = half };
        try decoder.process(&.{ z, i, z, z }, out, turn);
        var rear_front_energy: f32 = 0;
        for (out) |pair| {
            try std.testing.expectApproxEqAbs(pair[0], pair[1], 0.00001);
            rear_front_energy += pair[0] * pair[0];
        }
        if (rate == 8_000) {
            try std.testing.expect(rear_front_energy < 0.000001);
        } else {
            try std.testing.expect(rear_front_energy > 0.001);
        }
    }
}
