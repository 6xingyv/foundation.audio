const std = @import("std");

/// Listener-local right-handed coordinates as in a standard SOFA listener:
/// +X front, +Y left, +Z up. Only direction, not distance, selects an HRIR.
pub const Direction = struct {
    x: f32,
    y: f32,
    z: f32,

    pub fn unit(self: Direction) ?Direction {
        if (!std.math.isFinite(self.x) or !std.math.isFinite(self.y) or !std.math.isFinite(self.z)) return null;
        const scale = @max(@abs(self.x), @abs(self.y), @abs(self.z));
        if (scale == 0) return null;
        const x = self.x / scale;
        const y = self.y / scale;
        const z = self.z / scale;
        const length = @sqrt(x * x + y * y + z * z);
        return .{ .x = x / length, .y = y / length, .z = z / length };
    }

    fn dot(self: Direction, other: Direction) f32 {
        return self.x * other.x + self.y * other.y + self.z * other.z;
    }
};

pub const Stereo = [2]f32;
const magic = "FAHRIR01";
const max_taps = 4096;
const max_directions = 65_536;
const max_coefficients = 8_388_608;

// Far-field Woodworth spherical-head ITD with a compact parametric pinna.
const head_radius_m: f32 = 0.0875;
const sound_m_s: f32 = 343;
const max_itd_s: f32 = head_radius_m / sound_m_s * (std.math.pi / 2.0 + 1.0);
// Finite geometric tail for the far-ear shadow.
const shadow_tail_s: f32 = 0.00055;
const shadow_corner_hz: f32 = 2200;
// Length of the *finite* spectral filter, including its direct tap. Smooth
// coefficient changes do not retain IIR state or add block/lookahead delay.
fn pinnaTaps(rate: u32) usize {
    return (rate * 3 + 7999) / 8000; // 0.375 ms, 18 taps at 48 kHz
}
const max_pinna_taps = pinnaTaps(384_000);
fn analyticTaps(rate: u32) usize {
    return samplesUp(rate, max_itd_s) + samplesUp(rate, shadow_tail_s) + pinnaTaps(rate);
}
pub const max_analytic_taps = analyticTaps(384_000);

fn samplesUp(rate: u32, seconds: f32) usize {
    return @intFromFloat(@ceil(@as(f32, @floatFromInt(rate)) * seconds));
}

fn representable(fs: f32, hz: f32) f32 {
    // Relax high-frequency cues smoothly rather than folding them below
    // Nyquist. At e.g. 8 kHz the high pinna notch is absent.
    const t = std.math.clamp((0.48 * fs - hz) / (0.08 * fs), 0, 1);
    return t * t * (3 - 2 * t);
}

fn addBand(out: []f32, fs: f32, center_hz: f32, q: f32, amount: f32) void {
    const gain = amount * representable(fs, center_hz);
    if (gain == 0) return;
    // RBJ constant-peak bandpass, expanded into a bounded FIR. The
    // recurrence is only used when generating taps, never on audio input.
    const phase = 2 * std.math.pi * center_hz / fs;
    const alpha = @sin(phase) / (2 * q);
    const a = 2 * @cos(phase) / (1 + alpha);
    const b = (alpha - 1) / (1 + alpha);
    const drive = gain * alpha / (1 + alpha);
    var recent: f32 = 0;
    var earlier: f32 = 0;
    for (out, 0..) |*tap, i| {
        const target = a * recent + b * earlier + if (i == 0) drive else if (i == 2) -drive else 0;
        tap.* += target;
        earlier = recent;
        recent = target;
    }
}

fn pinnaFilter(fs: f32, direction: Direction, out: []f32) void {
    @memset(out, 0);
    // Independent, continuous direction controls, all symmetric left to
    // right. One sliding comb cannot encode both x and z. No fake L/R
    // offset for a midline source. See docs/spatial-hrtf-model.md.
    const front = @max(direction.x, 0);
    const front_weight = front * @sqrt(@sqrt(front));
    const rear = @max(-direction.x, 0);
    const rear_weight = rear * @sqrt(rear);
    const up = @max(direction.z, 0);
    const above = up * up;
    const down = @max(-direction.z, 0);
    const down_sq = down * down;
    const down_fourth = down_sq * down_sq;
    const below = down_fourth * down_fourth;

    addBand(out, fs, 8400 + 2700 * direction.z, 1.9, -0.85 * front_weight - 0.66 * rear_weight);
    addBand(out, fs, 4750, 3, -0.41 * rear_weight);
    addBand(out, fs, 16_400, 1.1, -0.76 * rear_weight);
    addBand(out, fs, 16_000, 1, 0.37 * front_weight);
    addBand(out, fs, 2700, 0.73, -0.21 * above);
    addBand(out, fs, 6600, 5, 0.70 * above);

    // Below the listener the reference has much broader upper-midrange
    // attenuation. Blend in a DC-preserving one-pole lowpass continuously
    // towards the nadir; this trim is independent of the notch location.
    const shelf = 0.80 * below * representable(fs, 1800);
    if (shelf != 0) {
        const decay = -2 * std.math.pi * 1800 / fs;
        const pole = @exp(decay);
        var tap = shelf * (1 - pole) / (1 - @exp(decay * @as(f32, @floatFromInt(out.len))));
        for (out) |*sample| {
            sample.* += tap;
            tap *= pole;
        }
    }
    // Truncation removes part of each IIR tail. Restore exact unity DC,
    // without direction-dependent gain at low frequencies.
    var sum: f32 = 0;
    for (out) |v| sum += v;
    out[0] += 1 - sum;
}

fn delayedTap(taps: []const f32, i: usize, delay: usize, fraction: f32) f32 {
    if (i < delay) return 0;
    const index = i - delay;
    const first = if (index < taps.len) taps[index] else 0;
    const second = if (index > 0 and index - 1 < taps.len) taps[index - 1] else 0;
    return first * (1 - fraction) + second * fraction;
}

fn analyticFilter(rate: u32, direction: Direction, out: []Stereo) void {
    const lateral = std.math.clamp(@abs(direction.y), 0, 1);
    const near: usize = if (direction.y < 0) 1 else 0;
    const far = 1 - near;

    const fs: f32 = @floatFromInt(rate);
    const seconds = head_radius_m / sound_m_s * (std.math.asin(lateral) + lateral);
    const delay = fs * seconds;
    const whole: usize = @intFromFloat(@floor(delay));
    const fraction = delay - @as(f32, @floatFromInt(whole));
    const high_gain = 1 - 0.62 * lateral;

    var pinna_buf: [max_pinna_taps]f32 = undefined;
    const pinna = pinna_buf[0..pinnaTaps(rate)];
    pinnaFilter(fs, direction, pinna);

    // Convolve that correction with the unchanged far-ear fractional
    // arrival and truncated one-pole shadow. Sliding recurrence subtracts
    // the expired tap, so synthesis is O(taps), not a dense convolution.
    const count = samplesUp(rate, shadow_tail_s);
    const decay = -2 * std.math.pi * shadow_corner_hz / fs;
    const pole = @exp(decay);
    const expired = @exp(decay * @as(f32, @floatFromInt(count)));
    const weight = (1 - high_gain) * (1 - pole) / (1 - expired);
    var tail: f32 = 0;
    for (out, 0..) |*pair, i| {
        const arrival = delayedTap(pinna, i, whole, fraction);
        const removed = if (i >= count) delayedTap(pinna, i - count, whole, fraction) else 0;
        tail = pole * tail + weight * (arrival - expired * removed);
        pair[near] = if (i < pinna.len) pinna[i] else 0;
        pair[far] = high_gain * arrival + tail;
    }
}

/// Immutable after creation: keep the bank alive while any Fir is using it.
/// Measured taps are direction-major, then tap-major, then [left, right].
/// The analytic mode stores no measurements and computes taps on demand.
pub const Bank = struct {
    sample_rate: u32,
    taps: usize,
    directions: []const Direction,
    impulse: []const Stereo,
    model: enum { measured, spherical_head, measured_grid } = .measured,
    grid: Grid = .{},

    pub const Grid = struct {
        azimuths: usize = 0,
        elevations: usize = 0,

        pub fn count(self: Grid) usize {
            return 2 + self.azimuths * (self.elevations - 2);
        }

        fn cell(self: Grid, row: usize, column: usize) usize {
            if (row == 0) return 0;
            if (row == self.elevations - 1) return self.count() - 1;
            return 1 + self.azimuths * (row - 1) + column;
        }
    };

    pub fn supportsGridRate(rate: u32) bool {
        // At higher rates, retain the existing bounded analytic path.
        return rate >= 32_000 and rate <= 96_000;
    }

    /// Decode the pinned built-in asset on the control worker only. Both
    /// ears and the shared time reference are in each interleaved record.
    pub fn builtin(a: std.mem.Allocator, playback_rate: u32) !Bank {
        if (!supportsGridRate(playback_rate)) return analytic(playback_rate);
        return loadGrid(a, @embedFile("data/ku100.fahgrid"));
    }

    pub fn objectGrid(a: std.mem.Allocator) !Bank {
        return loadGrid(a, @embedFile("data/objects.fahgrid"));
    }

    fn loadGrid(a: std.mem.Allocator, bytes: []const u8) !Bank {
        if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..8], "FAHGRID1")) return error.InvalidHrirBank;
        const rate = std.mem.readInt(u32, bytes[8..12], .little);
        const grid: Grid = .{
            .azimuths = std.mem.readInt(u32, bytes[12..16], .little),
            .elevations = std.mem.readInt(u32, bytes[16..20], .little),
        };
        const taps = std.mem.readInt(u32, bytes[20..24], .little);
        if (rate != 48_000 or !((grid.azimuths == 32 and grid.elevations == 13) or (grid.azimuths == 128 and grid.elevations == 49)) or taps != 96 or bytes.len != 24 + grid.count() * taps * 4)
            return error.InvalidHrirBank;
        const impulse = try a.alloc(Stereo, grid.count() * taps);
        var offset: usize = 24;
        for (impulse) |*tap| {
            for (tap) |*ear| {
                const q = std.mem.readInt(i16, bytes[offset..][0..2], .little);
                ear.* = @as(f32, @floatFromInt(q)) / 32767;
                offset += 2;
            }
        }
        return .{ .sample_rate = rate, .taps = taps, .directions = &.{}, .impulse = impulse, .model = .measured_grid, .grid = grid };
    }

    pub fn directionCount(self: *const Bank) usize {
        return if (self.model == .measured_grid) self.grid.count() else self.directions.len;
    }

    fn gridFilter(self: *const Bank, d: Direction, out: []Stereo) void {
        const az = std.math.atan2(d.y, d.x) * @as(f32, @floatFromInt(self.grid.azimuths)) / (2 * std.math.pi);
        const wrapped = if (az < 0) az + @as(f32, @floatFromInt(self.grid.azimuths)) else az;
        const el = (std.math.asin(std.math.clamp(d.z, -1, 1)) / @as(f32, std.math.pi) + 0.5) *
            @as(f32, @floatFromInt(self.grid.elevations - 1));
        const floored: usize = @intFromFloat(@floor(wrapped));
        const col = floored % self.grid.azimuths;
        const next_col = (col + 1) % self.grid.azimuths;
        const row = @min(self.grid.elevations - 1, @as(usize, @intFromFloat(@max(0, el))));
        const next_row = @min(row + 1, self.grid.elevations - 1);
        const t = wrapped - @as(f32, @floatFromInt(floored));
        const u = std.math.clamp(el - @as(f32, @floatFromInt(row)), 0, 1);
        const idx = [4]usize{ self.grid.cell(row, col), self.grid.cell(row, next_col), self.grid.cell(next_row, col), self.grid.cell(next_row, next_col) };
        const weights = [4]f32{ (1 - t) * (1 - u), t * (1 - u), (1 - t) * u, t * u };
        @memset(out, .{ 0, 0 });
        for (idx, weights) |i, amount| {
            if (amount == 0) continue;
            for (out, self.impulse[i * self.taps ..][0..self.taps]) |*dst, value| {
                dst[0] += amount * value[0];
                dst[1] += amount * value[1];
            }
        }
    }

    /// The spherical-head and parametric pinna functions cover every direction.
    /// Recreate the bank at the point of use, not by resampling a table.
    pub fn analytic(rate: u32) !Bank {
        if (rate < 8_000 or rate > 384_000) return error.InvalidHrirBank;
        return .{
            .sample_rate = rate,
            .taps = analyticTaps(rate),
            .directions = &.{},
            .impulse = &.{},
            .model = .spherical_head,
        };
    }

    fn validShape(rate: u32, directions: usize, taps: usize) bool {
        return rate > 0 and directions > 0 and directions <= max_directions and
            taps > 0 and taps <= max_taps and directions * taps <= max_coefficients;
    }

    fn readFloat(bytes: []const u8, offset: *usize) f32 {
        const bits = std.mem.readInt(u32, bytes[offset.*..][0..4], .little);
        offset.* += 4;
        return @bitCast(bits);
    }

    /// Decode an offline-converted little-endian bank (no HDF5 dependency):
    /// 8 byte magic; u32 sample rate, direction count, tap count; then each
    /// measurement's xyz f32 and tap_count pairs of interleaved f32 L/R taps.
    /// Delay, if any, is already included in the taps, not a second time axis.
    pub fn load(a: std.mem.Allocator, bytes: []const u8) !Bank {
        if (bytes.len < 20 or !std.mem.eql(u8, bytes[0..8], magic)) return error.InvalidHrirBank;
        const rate = std.mem.readInt(u32, bytes[8..12], .little);
        const count: usize = std.mem.readInt(u32, bytes[12..16], .little);
        const taps: usize = std.mem.readInt(u32, bytes[16..20], .little);
        if (!validShape(rate, count, taps) or bytes.len != 20 + count * (12 + taps * 8)) return error.InvalidHrirBank;
        const directions = try a.alloc(Direction, count);
        errdefer a.free(directions);
        const impulse = try a.alloc(Stereo, count * taps);
        errdefer a.free(impulse);
        var offset: usize = 20;
        for (directions, 0..) |*direction, i| {
            const x = readFloat(bytes, &offset);
            const y = readFloat(bytes, &offset);
            const z = readFloat(bytes, &offset);
            direction.* = (Direction{ .x = x, .y = y, .z = z }).unit() orelse return error.InvalidHrirBank;
            for (impulse[i * taps ..][0..taps]) |*pair| {
                const left = readFloat(bytes, &offset);
                const right = readFloat(bytes, &offset);
                if (!std.math.isFinite(left) or !std.math.isFinite(right)) return error.InvalidHrirBank;
                pair.* = .{ left, right };
            }
        }
        return .{ .sample_rate = rate, .taps = taps, .directions = directions, .impulse = impulse };
    }

    pub fn deinit(self: *Bank, a: std.mem.Allocator) void {
        if (self.model == .measured) {
            a.free(self.directions);
            a.free(self.impulse);
        }
        if (self.model == .measured_grid) a.free(self.impulse);
        self.* = undefined;
    }

    /// Normalized inverse squared chord-distance interpolation of the three
    /// nearest measured directions. Exactly measured directions are reproduced.
    /// This is directional HRIR interpolation, not a claim of SOFA resampling,
    /// minimum-phase interpolation, or perceptually matched extrapolation.
    pub fn filter(self: *const Bank, direction: Direction, out: []Stereo) void {
        if (self.model == .spherical_head) {
            analyticFilter(self.sample_rate, direction, out);
            return;
        }
        if (self.model == .measured_grid) return self.gridFilter(direction, out);
        const max = @min(3, self.directions.len);
        var index: [3]usize = @splat(0);
        var score: [3]f32 = @splat(-2);
        for (self.directions, 0..) |sample, i| {
            const dot = sample.dot(direction);
            for (0..max) |j| {
                if (dot <= score[j]) continue;
                var k = max - 1;
                while (k > j) : (k -= 1) {
                    index[k] = index[k - 1];
                    score[k] = score[k - 1];
                }
                index[j] = i;
                score[j] = dot;
                break;
            }
        }
        if (score[0] >= 1 - 0.0000001) {
            @memcpy(out, self.impulse[index[0] * self.taps ..][0..self.taps]);
            return;
        }
        var weights: [3]f32 = @splat(0);
        var total: f32 = 0;
        for (weights[0..max], score[0..max]) |*w, dot| {
            w.* = 1 / @max(1 - dot, 0.0000001);
            total += w.*;
        }
        @memset(out, .{ 0, 0 });
        for (index[0..max], weights[0..max]) |i, w| {
            const gain = w / total;
            for (out, self.impulse[i * self.taps ..][0..self.taps]) |*pair, tap| {
                pair[0] += gain * tap[0];
                pair[1] += gain * tap[1];
            }
        }
    }
};

// Compact defaults can have many moving emitters. Double the history
// so the dot products have no wrap-dependent branch in their inner loop;
// keep planar coefficients for four-lane F32 SIMD on SSE/NEON. External
// banks and the analytic fallback retain the previous scalar path.
const GridFir = struct {
    const V = @Vector(4, f32);
    storage: []f32,
    taps: usize,
    cursor: usize = 0,

    fn init(a: std.mem.Allocator, taps: usize) !GridFir {
        const padded = (taps + 3) & ~@as(usize, 3);
        const storage = try a.alloc(f32, padded * 6);
        @memset(storage, 0);
        return .{ .storage = storage, .taps = padded };
    }

    fn reset(self: *GridFir) void {
        @memset(self.storage[0 .. self.taps * 2], 0);
        self.cursor = 0;
    }

    fn set(self: *GridFir, old: []const Stereo, target: []const Stereo) void {
        const n = self.taps;
        for (old, target, 0..) |a, b, i| {
            self.storage[2 * n + i] = b[0];
            self.storage[3 * n + i] = b[1];
            self.storage[4 * n + i] = a[0];
            self.storage[5 * n + i] = a[1];
        }
    }

    fn next(self: *GridFir, value: f32) []const f32 {
        const n = self.taps;
        self.cursor = if (self.cursor == 0) n - 1 else self.cursor - 1;
        self.storage[self.cursor] = value;
        self.storage[self.cursor + n] = value;
        return self.storage[self.cursor..][0..n];
    }

    fn stereo(self: *const GridFir, input: []const f32, comptime fade: bool, mix: f32) Stereo {
        const n = self.taps;
        const target_l = self.storage[2 * n ..][0..n];
        const target_r = self.storage[3 * n ..][0..n];
        const old_l = self.storage[4 * n ..][0..n];
        const old_r = self.storage[5 * n ..][0..n];
        var l: V = @splat(0);
        var r: V = @splat(0);
        var a: V = @splat(0);
        var b: V = @splat(0);
        var i: usize = 0;
        while (i < n) : (i += 4) {
            const x: V = input[i..][0..4].*;
            const yl: V = target_l[i..][0..4].*;
            const yr: V = target_r[i..][0..4].*;
            l += x * yl;
            r += x * yr;
            if (fade) {
                const al: V = old_l[i..][0..4].*;
                const ar: V = old_r[i..][0..4].*;
                a += x * al;
                b += x * ar;
            }
        }
        if (fade) {
            const t: V = @splat(mix);
            l = a + t * (l - a);
            r = b + t * (r - b);
        }
        return .{ @reduce(.Add, l), @reduce(.Add, r) };
    }
};

/// One mono source per FIR history; outputs accumulate into stereo. All
/// allocation occurs at init. Direction changes and rendering are bounded,
/// synchronous and perform no locks, allocations, or I/O. Keep control and
/// rendering for a given Fir on the same thread or externally serialize them.
pub const Fir = struct {
    bank: *const Bank,
    history: []f32,
    from: []Stereo,
    to: []Stereo,
    cursor: usize = 0,
    remaining: usize = 0,
    smooth_frames: usize,
    last: ?Direction = null,
    grid_fir: ?GridFir = null,

    pub fn init(a: std.mem.Allocator, bank: *const Bank, sample_rate: u32, initial: Direction, smooth_frames: usize) !Fir {
        if (sample_rate != bank.sample_rate) return error.HrirSampleRateMismatch;
        const direction = initial.unit() orelse return error.InvalidHrirDirection;
        const history = try a.alloc(f32, bank.taps);
        errdefer a.free(history);
        @memset(history, 0);
        const from = try a.alloc(Stereo, bank.taps);
        errdefer a.free(from);
        const to = try a.alloc(Stereo, bank.taps);
        errdefer a.free(to);
        bank.filter(direction, to);
        @memcpy(from, to);
        var fast = if (bank.model == .measured_grid) try GridFir.init(a, bank.taps) else null;
        if (fast) |*kernel| kernel.set(from, to);
        return .{ .bank = bank, .history = history, .from = from, .to = to, .smooth_frames = smooth_frames, .last = direction, .grid_fir = fast };
    }

    pub fn deinit(self: *Fir, a: std.mem.Allocator) void {
        if (self.grid_fir) |kernel| a.free(kernel.storage);
        a.free(self.history);
        a.free(self.from);
        a.free(self.to);
        self.* = undefined;
    }

    /// Discontinuity drops prior audio and the unfinished filter fade. HRIRs
    /// encode acoustic arrival, but direct convolution adds no scheduling
    /// or lookahead delay of its own.
    pub fn reset(self: *Fir) void {
        @memset(self.history, 0);
        if (self.grid_fir) |*kernel| kernel.reset();
        self.cursor = 0;
        self.remaining = 0;
    }

    fn mix(self: *const Fir) f32 {
        return if (self.remaining == 0) 1 else @as(f32, @floatFromInt(self.smooth_frames - self.remaining)) /
            @as(f32, @floatFromInt(self.smooth_frames));
    }

    /// Re-aim while keeping the effective current filter, even during a fade.
    /// Pick an update cadence suitable for the bank size (linear direction
    /// search) and smooth_frames; this correctness baseline is not a benchmark.
    pub fn setDirection(self: *Fir, value: Direction) bool {
        const direction = value.unit() orelse return false;
        if (self.last) |previous| {
            if (previous.x == direction.x and previous.y == direction.y and previous.z == direction.z) return true;
        }
        const t = self.mix();
        for (self.from, self.to) |*a, b| {
            a[0] += t * (b[0] - a[0]);
            a[1] += t * (b[1] - a[1]);
        }
        self.bank.filter(direction, self.to);
        if (self.grid_fir) |*kernel| kernel.set(self.from, self.to);
        self.remaining = self.smooth_frames;
        self.last = direction;
        return true;
    }

    /// The source and destination must not alias. Returns false without
    /// mutating state if buffer lengths differ.
    pub fn processAdd(self: *Fir, mono: []const f32, stereo: []Stereo) bool {
        if (mono.len != stereo.len) return false;
        if (self.grid_fir) |*kernel| {
            for (mono, stereo) |sample, *out| {
                const input = kernel.next(sample);
                const pair = if (self.remaining > 0) pair: {
                    self.remaining -= 1;
                    break :pair kernel.stereo(input, true, self.mix());
                } else kernel.stereo(input, false, 0);
                out[0] += pair[0];
                out[1] += pair[1];
            }
            return true;
        }
        for (mono, stereo) |sample, *out| {
            self.history[self.cursor] = sample;
            var old: Stereo = .{ 0, 0 };
            var current: Stereo = .{ 0, 0 };
            var j = self.cursor;
            const fading = self.remaining != 0;
            for (self.to, self.from) |b, a| {
                const x = self.history[j];
                current[0] += x * b[0];
                current[1] += x * b[1];
                if (fading) {
                    old[0] += x * a[0];
                    old[1] += x * a[1];
                }
                j = if (j == 0) self.history.len - 1 else j - 1;
            }
            if (fading) {
                self.remaining -= 1;
                const t = self.mix();
                current[0] = old[0] + t * (current[0] - old[0]);
                current[1] = old[1] + t * (current[1] - old[1]);
            }
            out[0] += current[0];
            out[1] += current[1];
            self.cursor += 1;
            if (self.cursor == self.history.len) self.cursor = 0;
        }
        return true;
    }
};

fn exampleBytes() [76]u8 {
    var bytes: [76]u8 = undefined;
    @memcpy(bytes[0..8], magic);
    std.mem.writeInt(u32, bytes[8..12], 48000, .little);
    std.mem.writeInt(u32, bytes[12..16], 2, .little);
    std.mem.writeInt(u32, bytes[16..20], 2, .little);
    const values = [_]f32{ 1, 0, 0, 1, 0.25, 0.5, -0.25, 0, 1, 0, 0, 1, -0.5, 0.5 };
    for (values, 0..) |value, i| std.mem.writeInt(u32, bytes[20 + i * 4 ..][0..4], @bitCast(value), .little);
    return bytes;
}

test "explicit HRIR impulse response matches both ears across block boundaries" {
    const a = std.testing.allocator;
    var bank = try Bank.load(a, &exampleBytes());
    defer bank.deinit(a);
    try std.testing.expectError(error.HrirSampleRateMismatch, Fir.init(a, &bank, 44100, .{ .x = 1, .y = 0, .z = 0 }, 4));
    var fir = try Fir.init(a, &bank, 48000, .{ .x = 1, .y = 0, .z = 0 }, 0);
    defer fir.deinit(a);
    var out: [3]Stereo = @splat(.{ 0, 0 });
    try std.testing.expect(fir.processAdd(&.{1}, out[0..1]));
    try std.testing.expect(fir.processAdd(&.{ 0, 0 }, out[1..3]));
    try std.testing.expectEqualSlices(Stereo, &.{ .{ 1, 0.25 }, .{ 0.5, -0.25 }, .{ 0, 0 } }, &out);
}

test "equal angular distance interpolates left and right taps and reset zeroes history" {
    const a = std.testing.allocator;
    var bank = try Bank.load(a, &exampleBytes());
    defer bank.deinit(a);
    var fir = try Fir.init(a, &bank, 48000, .{ .x = 1, .y = 1, .z = 0 }, 0);
    defer fir.deinit(a);
    var out: [2]Stereo = @splat(.{ 0, 0 });
    try std.testing.expect(fir.processAdd(&.{1}, out[0..1]));
    fir.reset();
    try std.testing.expect(fir.processAdd(&.{0}, out[1..2]));
    try std.testing.expectEqualSlices(Stereo, &.{ .{ 0.5, 0.625 }, .{ 0, 0 } }, &out);
}

test "redirect during filter fade keeps effective filter and current history" {
    const a = std.testing.allocator;
    var bank = try Bank.load(a, &exampleBytes());
    defer bank.deinit(a);
    const front: Direction = .{ .x = 1, .y = 0, .z = 0 };
    var fir = try Fir.init(a, &bank, 48000, front, 4);
    defer fir.deinit(a);
    try std.testing.expect(fir.setDirection(.{ .x = 0, .y = 1, .z = 0 }));
    var out: [6]Stereo = @splat(.{ 0, 0 });
    try std.testing.expect(fir.processAdd(&.{ 1, 1 }, out[0..2]));
    try std.testing.expectEqual(@as(Stereo, .{ 0.5, 0.75 }), out[1]);
    try std.testing.expect(fir.setDirection(front));
    try std.testing.expect(fir.processAdd(&.{ 1, 1, 1, 1 }, out[2..]));
    try std.testing.expectEqual(@as(Stereo, .{ 0.75, 0.5625 }), out[2]);
    try std.testing.expectEqual(@as(Stereo, .{ 1.5, 0 }), out[5]);
}

test "bank rejects truncated, zero-length direction and nonfinite taps" {
    const a = std.testing.allocator;
    var bytes = exampleBytes();
    try std.testing.expectError(error.InvalidHrirBank, Bank.load(a, bytes[0..75]));
    std.mem.writeInt(u32, bytes[20..24], 0, .little);
    try std.testing.expectError(error.InvalidHrirBank, Bank.load(a, &bytes));
    bytes = exampleBytes();
    std.mem.writeInt(u32, bytes[32..36], 0x7fc00000, .little);
    try std.testing.expectError(error.InvalidHrirBank, Bank.load(a, &bytes));
}

test "analytic HRTF mirrors near and far ears and matches Woodworth delay" {
    var bank = try Bank.analytic(48000);
    defer bank.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), bank.directions.len);
    try std.testing.expectEqual(@as(usize, 0), bank.impulse.len);
    var left: [max_taps]Stereo = undefined;
    var right: [max_taps]Stereo = undefined;
    bank.filter(.{ .x = 0, .y = 1, .z = 0 }, left[0..bank.taps]);
    bank.filter(.{ .x = 0, .y = -1, .z = 0 }, right[0..bank.taps]);

    const arrival: usize = @intFromFloat(@floor(max_itd_s * 48000));
    try std.testing.expectEqual(@as(f32, 1), left[0][0]);
    try std.testing.expectEqual(@as(usize, 31), arrival);
    for (left[0..arrival]) |pair| try std.testing.expectEqual(@as(f32, 0), pair[1]);
    try std.testing.expect(left[arrival][1] > 0 and left[arrival + 1][1] > 0);
    for (left[0..bank.taps], right[0..bank.taps]) |a, b| {
        try std.testing.expectEqual(a[0], b[1]);
        try std.testing.expectEqual(a[1], b[0]);
    }
}

test "analytic head and pinna have finite bounded taps, unity DC and high-frequency shadow" {
    for ([_]u32{ 8_000, 44_100, 48_000, 96_000, 384_000 }) |rate| {
        const bank = try Bank.analytic(rate);
        try std.testing.expect(bank.taps <= max_analytic_taps);
        for ([_]Direction{
            .{ .x = 1, .y = 0, .z = 0 },
            .{ .x = -1, .y = 0, .z = 0 },
            .{ .x = 0.6, .y = 0, .z = -0.8 }, // longest reflection
            .{ .x = 0, .y = 1, .z = 0 }, // longest interaural delay
            .{ .x = 0.48, .y = 0.8, .z = -0.36 },
            .{ .x = 0, .y = 0, .z = 1 },
        }) |direction| {
            var taps: [max_analytic_taps]Stereo = undefined;
            bank.filter(direction, taps[0..bank.taps]);
            var dc: [2]f32 = .{ 0, 0 };
            for (taps[0..bank.taps]) |pair| {
                for (&dc, pair) |*sum, tap| {
                    try std.testing.expect(std.math.isFinite(tap) and @abs(tap) < 2);
                    sum.* += tap;
                }
            }
            for (dc) |sum| try std.testing.expectApproxEqAbs(@as(f32, 1), sum, 0.00001);
        }
    }

    const bank = try Bank.analytic(48_000);
    var taps: [max_analytic_taps]Stereo = undefined;
    bank.filter(.{ .x = 0, .y = 1, .z = 0 }, taps[0..bank.taps]);
    const response = taps[0..bank.taps];
    try std.testing.expect(magnitude(response, 1, 48_000, 8000) / magnitude(response, 0, 48_000, 8000) < 0.65);
    try std.testing.expectError(error.InvalidHrirBank, Bank.analytic(0));
}

fn magnitude(taps: []const Stereo, ear: usize, rate: u32, hz: f32) f32 {
    var real: f32 = 0;
    var imaginary: f32 = 0;
    for (taps, 0..) |pair, i| {
        const phase = @as(f32, @floatFromInt(i)) * 2 * std.math.pi * hz / @as(f32, @floatFromInt(rate));
        real += pair[ear] * @cos(phase);
        imaginary += pair[ear] * @sin(phase);
    }
    return @sqrt(real * real + imaginary * imaginary);
}

test "pinna distinguishes sagittal directions with independent elevation and front-back cues" {
    for ([_]u32{ 44_100, 48_000, 96_000, 384_000 }) |rate| {
        const bank = try Bank.analytic(rate);
        var responses: [4][max_analytic_taps]Stereo = undefined;
        for ([_]Direction{
            .{ .x = 1, .y = 0, .z = 0 },
            .{ .x = -1, .y = 0, .z = 0 },
            .{ .x = 0, .y = 0, .z = 1 },
            .{ .x = 0, .y = 0, .z = -1 },
        }, &responses) |direction, *out| {
            bank.filter(direction, out[0..bank.taps]);
            for (out[0..bank.taps]) |pair| try std.testing.expectEqual(pair[0], pair[1]);
        }
        const front = responses[0][0..bank.taps];
        const rear = responses[1][0..bank.taps];
        const top = responses[2][0..bank.taps];
        const bottom = responses[3][0..bank.taps];
        try std.testing.expect(magnitude(front, 0, rate, 4750) > magnitude(rear, 0, rate, 4750) + 0.23);
        try std.testing.expect(magnitude(top, 0, rate, 6600) > magnitude(bottom, 0, rate, 6600) + 0.65);
        // The legacy near-degenerate pairs require their own checks.
        try std.testing.expect(magnitude(top, 0, rate, 8400) > magnitude(rear, 0, rate, 8400) + 0.3);
        try std.testing.expect(magnitude(front, 0, rate, 4000) > magnitude(bottom, 0, rate, 4000) + 0.25);
    }
}

test "pinna notch moves smoothly and unrepresentable bands do not alias" {
    const bank = try Bank.analytic(48_000);
    var a: [max_analytic_taps]Stereo = undefined;
    var b: [max_analytic_taps]Stereo = undefined;
    const front = a[0..bank.taps];
    const raised = b[0..bank.taps];
    bank.filter(.{ .x = 1, .y = 0, .z = 0 }, front);
    bank.filter(.{ .x = 0.8, .y = 0, .z = 0.6 }, raised);
    try std.testing.expect(magnitude(front, 0, 48_000, 8400) < magnitude(raised, 0, 48_000, 8400) - 0.25);
    try std.testing.expect(magnitude(raised, 0, 48_000, 10_020) < magnitude(front, 0, 48_000, 10_020) - 0.20);

    bank.filter((Direction{ .x = 0.8, .y = 0, .z = 0.60001 }).unit().?, front);
    var delta: f32 = 0;
    for (front, raised) |s, t| delta += @abs(s[0] - t[0]);
    try std.testing.expect(delta < 0.0001);

    const narrowband = try Bank.analytic(8_000);
    const h = a[0..narrowband.taps];
    for ([_]f32{ -1, 1 }) |x| {
        narrowband.filter(.{ .x = x, .y = 0, .z = 0 }, h);
        try std.testing.expectEqual(@as(Stereo, .{ 1, 1 }), h[0]);
        for (h[1..]) |pair| try std.testing.expectEqual(@as(Stereo, .{ 0, 0 }), pair);
    }
}

test "compact KU100 loads and reproduces cardinal measurement cells at 48k" {
    const a = std.testing.allocator;
    var b = try Bank.builtin(a, 48_000);
    defer b.deinit(a);
    try std.testing.expectEqual(@as(usize, 354), b.directionCount());
    var f: [96]Stereo = undefined;
    for ([_]Direction{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = -1, .y = 0, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 0, .z = -1 } }, [_]usize{ b.grid.cell(6, 0), b.grid.cell(6, 16), b.grid.cell(12, 0), b.grid.cell(0, 0) }) |dir, idx| {
        b.filter(dir, &f);
        try std.testing.expectEqualSlices(Stereo, b.impulse[idx * b.taps ..][0..b.taps], &f);
    }
    const low = try Bank.builtin(a, 22_050);
    try std.testing.expect(low.model == .spherical_head);
    try std.testing.expectError(error.InvalidHrirBank, Bank.loadGrid(a, "bad grid"));
}

test "compact KU100 interpolation wraps its azimuth seam and converges at poles" {
    const a = std.testing.allocator;
    var b = try Bank.builtin(a, 48_000);
    defer b.deinit(a);
    var x: [96]Stereo = undefined;
    var y: [96]Stereo = undefined;
    for ([_][2]Direction{
        .{ .{ .x = 1, .y = 0.00001, .z = 0 }, .{ .x = 1, .y = -0.00001, .z = 0 } },
        .{ .{ .x = 0.00001, .y = 0, .z = 1 }, .{ .x = -0.00001, .y = 0, .z = 1 } },
    }) |pair| {
        b.filter(pair[0].unit().?, &x);
        b.filter(pair[1].unit().?, &y);
        for (x, y) |l, r| for (l, r) |s0, s1|
            try std.testing.expectApproxEqAbs(s0, s1, 0.0002);
    }
}

test "compact grid fast FIR equals scalar convolution through retarget and reset" {
    const a = std.testing.allocator;
    var bank = try Bank.builtin(a, 48_000);
    defer bank.deinit(a);
    var fast = try Fir.init(a, &bank, 48_000, .{ .x = 1, .y = 0, .z = 0 }, 144);
    defer fast.deinit(a);
    var scalar = try Fir.init(a, &bank, 48_000, .{ .x = 1, .y = 0, .z = 0 }, 144);
    a.free(scalar.grid_fir.?.storage);
    scalar.grid_fir = null;
    defer scalar.deinit(a);
    for (0..9) |block| {
        var input: [64]f32 = undefined;
        for (&input, 0..) |*v, i| v.* = 0.3 * @sin(@as(f32, @floatFromInt(block * input.len + i)) * 0.199);
        var y: [64]Stereo = @splat(.{ 0, 0 });
        var x: [64]Stereo = @splat(.{ 0, 0 });
        const ph = @as(f32, @floatFromInt(block)) * 1.2;
        const direction: Direction = .{ .x = @cos(ph), .y = @sin(ph), .z = -0.5 };
        if (block == 5) {
            fast.reset();
            scalar.reset();
        }
        try std.testing.expect(fast.setDirection(direction));
        try std.testing.expect(scalar.setDirection(direction));
        try std.testing.expect(fast.processAdd(&input, &x));
        try std.testing.expect(scalar.processAdd(&input, &y));
        for (x, y) |ff, ss| for (ff, ss) |f, t|
            try std.testing.expectApproxEqAbs(f, t, 0.000002);
    }
}
