const std = @import("std");

pub const Complex = std.math.Complex(f32);
pub const fft_size = 2048;
const reversal = blk: {
    @setEvalBranchQuota(50000);
    var table: [fft_size]u16 = undefined;
    for (&table, 0..) |*entry, i| entry.* = @bitReverse(@as(u11, @intCast(i)));
    break :blk table;
};
const twiddles = blk: {
    @setEvalBranchQuota(50000);
    var table: [fft_size / 2]Complex = undefined;
    for (&table, 0..) |*w, i| {
        const phase = (2.0 * std.math.pi / @as(f32, fft_size)) * @as(f32, @floatFromInt(i));
        w.* = .init(@cos(phase), -@sin(phase));
    }
    break :blk table;
};

pub fn transform(scratch: *[fft_size]Complex, inverse: bool) void {
    for (reversal, 0..) |j, i| {
        if (j > i) std.mem.swap(Complex, &scratch[i], &scratch[j]);
    }
    var width: usize = 2;
    while (width <= fft_size) : (width *= 2) {
        const half = width / 2;
        var start: usize = 0;
        while (start < fft_size) : (start += width) {
            for (0..half) |k| {
                var w = twiddles[k * fft_size / width];
                if (inverse) w.im = -w.im;
                const a = scratch[start + k];
                const b = scratch[start + k + half].mul(w);
                scratch[start + k] = a.add(b);
                scratch[start + k + half] = a.sub(b);
            }
        }
    }
}
