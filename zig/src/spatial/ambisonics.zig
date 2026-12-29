const std = @import("std");

pub const max_order: u8 = 4;
pub const max_coefficients = (@as(usize, max_order) + 1) * (@as(usize, max_order) + 1);
pub const max_speakers = 32;
/// Cartesian SOFA axes: +X front, +Y left, +Z up.
pub const Direction = @Vector(3, f32);
pub const Speaker = struct {
    direction: Direction,
    lfe: bool = false,
};
const Row = [max_coefficients]f32;

pub const Error = error{ UnsupportedOrder, InvalidDirection, InvalidLayout, InvalidBlock };

pub fn coefficientCount(order: u8) Error!usize {
    if (order > max_order) return error.UnsupportedOrder;
    const n = @as(usize, order) + 1;
    return n * n;
}

/// Evaluate real spherical harmonics in ACN channel order with SN3D weights
/// (no Condon–Shortley phase). Thus degree 0 is 1 and degree 1 is [y, z, x]
/// for a unit direction, not the order or normalization used by FuMa/N3D.
/// Returns zeros after the last coefficient of the requested order.
pub fn basis(order: u8, direction: Direction) Error!Row {
    _ = try coefficientCount(order);
    const x: f64 = direction[0];
    const y: f64 = direction[1];
    const z: f64 = direction[2];
    const norm = @sqrt(x * x + y * y + z * z);
    if (!(norm > 0) or !std.math.isFinite(norm)) return error.InvalidDirection;
    const u = std.math.clamp(z / norm, -1, 1);
    const radial = @sqrt(@max(0, 1 - u * u));
    const azimuth = std.math.atan2(y, x);
    const upper: usize = order;

    var legendre: [max_order + 1][max_order + 1]f64 = @splat(@splat(0));
    legendre[0][0] = 1;
    for (1..upper + 1) |m| {
        legendre[m][m] = @as(f64, @floatFromInt(2 * m - 1)) * radial * legendre[m - 1][m - 1];
    }
    for (0..upper) |m| {
        legendre[m + 1][m] = @as(f64, @floatFromInt(2 * m + 1)) * u * legendre[m][m];
        for (m + 2..upper + 1) |n| {
            const numerator = @as(f64, @floatFromInt(2 * n - 1)) * u * legendre[n - 1][m] -
                @as(f64, @floatFromInt(n + m - 1)) * legendre[n - 2][m];
            legendre[n][m] = numerator / @as(f64, @floatFromInt(n - m));
        }
    }

    var row: Row = @splat(0);
    for (0..upper + 1) |n| {
        const m_zero = n * (n + 1);
        row[m_zero] = @floatCast(legendre[n][0]);
        var factorial_ratio: f64 = 1;
        for (1..n + 1) |m| {
            factorial_ratio /= @as(f64, @floatFromInt((n - m + 1) * (n + m)));
            const weight = @sqrt(2 * factorial_ratio) * legendre[n][m];
            const phi = @as(f64, @floatFromInt(m)) * azimuth;
            row[m_zero - m] = @floatCast(weight * @sin(phi));
            row[m_zero + m] = @floatCast(weight * @cos(phi));
        }
    }
    return row;
}

/// Basic equal-weight spherical sampling decoder. Each non-LFE speaker's row
/// is its SN3D spherical-harmonic evaluation divided by the number of non-LFE
/// speakers. An omni unit input therefore has unit aggregate pressure before
/// playback calibration. This is exact per the declared sampling rule; it is
/// not a regularized mode-matching or max-rE decoder and makes no sweet-spot
/// or coverage guarantee for sparse or irregular layouts. LFE is never fed;
/// any separately configured bass-management path owns that channel.
pub const DecodeMatrix = struct {
    order: u8,
    speaker_count: usize,
    rows: [max_speakers]Row,

    pub fn init(order: u8, speakers: []const Speaker) Error!DecodeMatrix {
        _ = try coefficientCount(order);
        if (speakers.len == 0 or speakers.len > max_speakers) return error.InvalidLayout;
        var active: usize = 0;
        for (speakers) |speaker| {
            if (!speaker.lfe) active += 1;
        }
        if (active == 0) return error.InvalidLayout;

        var result: DecodeMatrix = .{ .order = order, .speaker_count = speakers.len, .rows = @splat(@splat(0)) };
        const scale: f32 = 1 / @as(f32, @floatFromInt(active));
        for (speakers, result.rows[0..speakers.len]) |speaker, *row| {
            if (speaker.lfe) continue;
            row.* = try basis(order, speaker.direction);
            for (row) |*v| v.* *= scale;
        }
        return result;
    }

    /// Apply to one planar ACN/SN3D block and write ordered interleaved PCM.
    /// The output must not alias any input plane. Planes must all have exactly
    /// the same frame count. Invalid shapes are rejected before writing output.
    /// Nonfinite sample values are treated as missing (silence); finite sums
    /// saturate only at the f32 representable limit, not at +/-1.
    /// No allocation, locks, or blocking. Callers bound the frame count.
    pub fn decode(self: *const DecodeMatrix, output: []f32, planes: []const []const f32) Error!void {
        const channels = self.speaker_count;
        const coefficients = try coefficientCount(self.order);
        if (channels == 0 or channels > max_speakers or planes.len != coefficients or
            output.len % channels != 0) return error.InvalidBlock;
        const frames = output.len / channels;
        for (planes) |plane| {
            if (plane.len != frames) return error.InvalidBlock;
        }

        const limit: f64 = std.math.floatMax(f32);
        for (0..frames) |f| {
            var samples: Row = undefined;
            for (planes, 0..) |plane, i| samples[i] = if (std.math.isFinite(plane[f])) plane[f] else 0;
            for (self.rows[0..channels], output[f * channels ..][0..channels]) |*row, *dst| {
                var sum: f64 = 0;
                for (row[0..coefficients], samples[0..coefficients]) |g, s| {
                    sum += @as(f64, g) * @as(f64, s);
                }
                dst.* = @floatCast(std.math.clamp(sum, -limit, limit));
            }
        }
    }
};

test "ACN/SN3D cardinal and zenith analytic coefficients" {
    const front = try basis(1, .{ 2, 0, 0 });
    const left = try basis(1, .{ 0, 4, 0 });
    const up = try basis(4, .{ 0, 0, 2 });
    try std.testing.expectEqualSlices(f32, &.{ 1, 0, 0, 1 }, front[0..4]);
    for ([_]f32{ 1, 1, 0, 0 }, left[0..4]) |want, got| try std.testing.expectApproxEqAbs(want, got, 0.000001);
    // P_n(1) = 1, all azimuth-dependent terms vanish at the pole.
    for (up, 0..) |value, i| try std.testing.expectEqual(@as(f32, if (i == 0 or i == 2 or i == 6 or i == 12 or i == 20) 1 else 0), value);
    const front_2 = try basis(2, .{ 1, 0, 0 });
    try std.testing.expectApproxEqAbs(@as(f32, -0.5), front_2[6], 0.000001);
    try std.testing.expectApproxEqAbs(@as(f32, @sqrt(3.0) / 2.0), front_2[8], 0.000001);
}

test "SN3D degree energy addition theorem through order 4" {
    const row = try basis(4, .{ 0.2, -0.78, 0.14 });
    for (0..5) |n| {
        var energy: f32 = 0;
        for (row[n * n .. (n + 1) * (n + 1)]) |v| energy += v * v;
        try std.testing.expectApproxEqAbs(@as(f32, 1), energy, 0.000002);
    }
}

test "order zero distributes omni to non-LFE only; invalid samples are silent" {
    const matrix = try DecodeMatrix.init(0, &.{
        .{ .direction = .{ 1, 0, 0 } },
        .{ .direction = .{ 0, 0, 0 }, .lfe = true },
        .{ .direction = .{ -1, 0, 0 } },
    });
    var output: [9]f32 = undefined;
    try matrix.decode(&output, &.{&.{ 1, -2, std.math.inf(f32) }});
    try std.testing.expectEqualSlices(f32, &.{ 0.5, 0, 0.5, -1, 0, -1, 0, 0, 0 }, &output);
}

test "planar first-order ACN mixes in explicit speaker order" {
    const matrix = try DecodeMatrix.init(1, &.{
        .{ .direction = .{ -1, 0, 0 } },
        .{ .direction = .{ 1, 0, 0 } },
    });
    var output: [4]f32 = undefined;
    try matrix.decode(&output, &.{ &.{ 1, 1 }, &.{ 0, 0 }, &.{ 0, 0 }, &.{ 1, -1 } });
    try std.testing.expectEqualSlices(f32, &.{ 0, 1, 1, 0 }, &output);
}

test "unsupported order, zero and nonfinite directions, LFE-only and malformed block are rejected" {
    try std.testing.expectError(error.UnsupportedOrder, coefficientCount(5));
    try std.testing.expectError(error.InvalidDirection, basis(0, .{ 0, 0, 0 }));
    try std.testing.expectError(error.InvalidDirection, basis(0, .{ 1, std.math.nan(f32), 0 }));
    try std.testing.expectError(error.InvalidLayout, DecodeMatrix.init(0, &.{}));
    try std.testing.expectError(error.InvalidLayout, DecodeMatrix.init(0, &.{.{ .direction = .{ 0, 0, 0 }, .lfe = true }}));

    const matrix = try DecodeMatrix.init(0, &.{.{ .direction = .{ 1, 0, 0 } }});
    var output = [2]f32{ 8, 9 };
    try std.testing.expectError(error.InvalidBlock, matrix.decode(&output, &.{}));
    try std.testing.expectError(error.InvalidBlock, matrix.decode(&output, &.{&.{1}}));
    try std.testing.expectEqualSlices(f32, &.{ 8, 9 }, &output);
}
