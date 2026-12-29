//! Shoebox image sources in world space. Positive X is front, Y left, Z up.
//! Specular geometry is independent of listener orientation, gain and spread.
//! Each emission writes future HOA arrivals; old sounds survive lane reuse.
const std = @import("std");
const hrtf = @import("hrtf.zig");
const objects = @import("objects.zig");
const hoa = @import("reflection_hoa.zig");
const Quaternion = @import("head_pose.zig").Quaternion;
const V = objects.Direction;
const max_slice = 32;
const update_slots = 96;
const refresh_per_quantum = 8;
const cold_per_quantum = 12;
const maximum_block = 4096;
// At most 129 epochs can be addressed by one maximum block at arbitrary phase.
const cold_history = maximum_block / max_slice + 2;
const Transition = struct {
    prior: [path_count]Path = undefined,
    remaining: usize = 0,
};
const ColdBudget = struct { epoch: ?usize = null, used: usize = 0 };
const refresh_phases = update_slots / refresh_per_quantum;
const max_low_taps = 32;
const room_flight_ms = 60;
pub const WallPressure = struct { low: f32, high: f32 };
const default_pressures: [6]WallPressure = .{
    .{ .low = 0.55, .high = 0.24 }, .{ .low = 0.56, .high = 0.26 },
    .{ .low = 0.52, .high = 0.28 }, .{ .low = 0.52, .high = 0.28 },
    .{ .low = 0.44, .high = 0.16 }, .{ .low = 0.49, .high = 0.34 },
};
pub const Materials = struct {
    walls: [6]WallPressure = default_pressures,
    shelf_hz: f32 = 3600,
};
const speed_of_sound: f32 = 343;
const Wall = struct { axis: usize, plane: f32 };
const walls = [_]Wall{
    .{ .axis = 0, .plane = 3.4 }, .{ .axis = 0, .plane = -2.8 },
    .{ .axis = 1, .plane = 2.7 }, .{ .axis = 1, .plane = -2.7 },
    .{ .axis = 2, .plane = 1.7 }, .{ .axis = 2, .plane = -1.35 },
};
const Spec = struct { a: usize, b: ?usize };
const path_count = 24;
const Material = [3]f32;

// The pressure response on wall w is h_w + (l_w - h_w) L(z). For two
// walls, expand the product into gains for raw, L and L^2 source waves.
fn material(s: Spec, settings: Materials) Material {
    const a = settings.walls[s.a];
    const da = a.low - a.high;
    if (s.b) |b| {
        const w = settings.walls[b];
        const dw = w.low - w.high;
        return .{ a.high * w.high, a.high * dw + w.high * da, da * dw };
    }
    return .{ a.high, da, 0 };
}

const Low = struct {
    count: usize,
    pole: f32,
    expired: f32,
    gain: f32,

    fn init(rate: u32, hz: f32) Low {
        const count = @min(max_low_taps, (rate + 2999) / 3000); // 0.333 ms
        const exponent = -2 * std.math.pi * hz / @as(f32, @floatFromInt(rate));
        const pole = @exp(exponent);
        const expired = @exp(exponent * @as(f32, @floatFromInt(count)));
        return .{ .count = count, .pole = pole, .expired = expired, .gain = (1 - pole) / (1 - expired) };
    }
};

const zero_sh: hoa.Field = @splat(0);
const Band = struct { direct: hoa.Field = zero_sh, low: hoa.Field = zero_sh, low_twice: hoa.Field = zero_sh };
const LowState = struct {
    ring: [max_low_taps]hoa.Field = @splat(zero_sh),
    state: hoa.Field = zero_sh,
    cursor: usize = 0,
    active: usize = 0,

    fn step(self: *LowState, low: Low, input: hoa.Field) hoa.Field {
        if (@reduce(.Or, input != zero_sh)) self.active = low.count;
        if (self.active == 0) return zero_sh;
        const old = self.ring[self.cursor];
        self.ring[self.cursor] = input;
        self.cursor += 1;
        if (self.cursor == low.count) self.cursor = 0;
        self.state = @mulAdd(hoa.Field, @splat(low.pole), self.state, @as(hoa.Field, @splat(low.gain)) * (input - @as(hoa.Field, @splat(low.expired)) * old));
        self.active -= 1;
        const result = self.state;
        if (self.active == 0) {
            // Latest nonzero slot expires immediately after the last FIR tap.
            self.ring[self.cursor] = zero_sh;
            self.state = zero_sh;
        }
        return result;
    }
};

const specs = all: {
    var s: [path_count]Spec = undefined;
    var n: usize = 0;
    for (0..6) |a| {
        s[n] = .{ .a = a, .b = null };
        n += 1;
    }
    for (0..6) |a| for (0..6) |b| {
        if (a == b) continue; // bouncing twice on the same face isn't specular
        // Orthogonal mirror operators commute: only one unfolded image,
        // physical wall order follows boundary crossings along its ray. Both
        // orderings of opposing parallel faces are distinct translations.
        if (walls[a].axis != walls[b].axis and b < a) continue;
        s[n] = .{ .a = a, .b = b };
        n += 1;
    };
    if (n != path_count) @compileError("incorrect 2nd order image count");
    break :all s;
};
const Path = struct { delay: usize = 0, weight: hoa.Field = @splat(0), kernel: [4]f32 = @splat(0) };
pub const Source = struct {
    refresh_slot: u8 = 0,
    primed: bool = false,
    entry_deferred: bool = false,
    entry_remaining: usize = 0,
    transition: Transition = .{},
    direction: ?V = null,
    radius: f32 = 1,
    desired: V = @splat(0),
    position: V = @splat(0),
    paths: [path_count]Path = @splat(.{}),
};

// Norm one in this engine represents one nominal metre. Clamp radially to
// the inside of the shoebox, never place a virtual source behind a wall.
fn position(direction: V, r: f32) V {
    const unit = objects.normalize(direction);
    var radius = r;
    inline for (walls) |w| {
        if (unit[w.axis] * w.plane > 0) radius = @min(radius, (w.plane / unit[w.axis]) * 0.98);
    }
    return unit * @as(V, @splat(radius));
}
fn geometry(s: Spec, p: V, direct: f32, rate: f32) Path {
    var img: [3]f32 = p;
    const a = walls[s.a];
    img[a.axis] = 2 * a.plane - img[a.axis];
    if (s.b) |b| {
        const w = walls[b];
        img[w.axis] = 2 * w.plane - img[w.axis];
    }
    const length = @sqrt(objects.dot(img, img));
    const dir = @as(V, img) * @as(V, @splat(1 / length));
    const gain: f32 = 0.46 / length;
    // The existing direct path is not delayed. Schedule excess path length.
    const samples = @max(0, (length - direct) * (rate / speed_of_sound));
    const base: usize = @intFromFloat(@floor(samples));
    const f = samples - @floor(samples);
    // 4-point Lagrange on [-1,0,1,2]. Very short relative delays use
    // causal linear interpolation rather than writing before the cursor.
    const lag = if (base == 0) [4]f32{ 1 - f, f, 0, 0 } else [4]f32{
        -f * (f - 1) * (f - 2) / 6, (f + 1) * (f - 1) * (f - 2) / 2, -(f + 1) * f * (f - 2) / 2, (f + 1) * f * (f - 1) / 6,
    };
    return .{ .delay = base -| 1, .kernel = lag, .weight = hoa.basis(.{ dir[0], dir[1], dir[2] }) * @as(hoa.Field, @splat(gain)) };
}

// Group only fixed, identical transfer functions within a pending emission
// interval. Geometry/material/kernel state is immutable in a group; all
// previously emitted FIR/delay tails live in the arrival ring. Moving a
// source in/out of a group cannot discard, duplicate or transfer its history.
const group_limit = 16;
const Group = struct {
    pos: ?V = null,
    cached: [path_count]Path = undefined,
    first: usize = 0,
    end: usize = 0,
};
pub const EarlyReflectionRenderer = struct {
    groups: []Group,
    group_audio: []f32,
    pending_groups: bool = false,
    rate: u32,
    low: Low,
    materials: [path_count]Material,
    last_update: [update_slots]?usize = @splat(null),
    cold: [cold_history]ColdBudget = @splat(.{}),
    phase_frames: usize = 0,
    decoder: hoa.Decoder,
    ring: []Band,
    low_state: LowState = .{},
    twice_first: LowState = .{},
    twice_second: LowState = .{},
    cursor: usize = 0,
    block_limit: usize,

    pub fn init(a: std.mem.Allocator, bank: *const hrtf.Bank, max_block: usize) !EarlyReflectionRenderer {
        return initWithMaterials(a, bank, max_block, .{});
    }

    pub fn initWithMaterials(a: std.mem.Allocator, bank: *const hrtf.Bank, max_block: usize, settings: Materials) !EarlyReflectionRenderer {
        if (!std.math.isFinite(settings.shelf_hz) or settings.shelf_hz < 2500 or settings.shelf_hz > 8000)
            return error.InvalidWallFrequency;
        var materials: [path_count]Material = undefined;
        for (settings.walls) |w| {
            if (!std.math.isFinite(w.low) or !std.math.isFinite(w.high) or w.low < 0 or w.low > 1 or w.high < 0 or w.high > 1)
                return error.InvalidWallPressure;
        }
        for (specs, &materials) |s, *m| m.* = material(s, settings);
        if (!hrtf.Bank.supportsGridRate(bank.sample_rate) or max_block == 0 or max_block > maximum_block) return error.InvalidEarlyReflectionRate;
        // The largest any |image| can be is < 19m with the constants above:
        // bound by the triangle inequality: two mirrors of a point in the
        // box across distinct opposing walls add at most 12.4m to |s|<4.8m.
        const cap = try std.math.ceilPowerOfTwo(usize, (bank.sample_rate * room_flight_ms + 999) / 1000 + max_block + 2 * max_low_taps + 3);
        const ring = try a.alloc(Band, cap);
        errdefer a.free(ring);
        @memset(ring, .{});
        const groups = try a.alloc(Group, group_limit);
        errdefer a.free(groups);
        @memset(groups, .{});
        const audio = try a.alloc(f32, group_limit * max_block);
        errdefer a.free(audio);
        @memset(audio, 0);
        return .{
            .groups = groups,
            .group_audio = audio,
            .rate = bank.sample_rate,
            .ring = ring,
            .block_limit = max_block,
            .decoder = try hoa.Decoder.init(a, bank),
            .low = Low.init(bank.sample_rate, settings.shelf_hz),
            .materials = materials,
        };
    }

    pub fn effectTailFrames(self: *const EarlyReflectionRenderer) usize {
        return (self.rate * room_flight_ms + 999) / 1000 + 2 * (self.low.count - 1) + 3 + self.decoder.coeff.len -| 1;
    }
    pub fn deinit(self: *EarlyReflectionRenderer, a: std.mem.Allocator) void {
        a.free(self.groups);
        a.free(self.group_audio);
        a.free(self.ring);
        self.decoder.deinit(a);
    }
    pub fn reset(self: *EarlyReflectionRenderer) void {
        self.cursor = 0;
        self.phase_frames = 0;
        self.last_update = @splat(null);
        self.cold = @splat(.{});
        for (self.groups) |*g| {
            g.end = 0;
            g.first = 0;
        }
        self.pending_groups = false;
        @memset(self.group_audio, 0);
        @memset(self.ring, .{});
        self.low_state = .{};
        self.twice_first = .{};
        self.twice_second = .{};
        self.decoder.reset();
    }
    pub fn paths(self: *const EarlyReflectionRenderer, p: V) [path_count]Path {
        var result: [path_count]Path = undefined;
        const d = @sqrt(objects.dot(p, p));
        for (specs, &result) |s, *path| path.* = geometry(s, p, d, @floatFromInt(self.rate));
        return result;
    }
    fn send(self: *EarlyReflectionRenderer, p: *const Path, m: Material, input: []const f32, at: usize) void {
        var filtered: [max_slice + 3]f32 = @splat(0);
        for (p.kernel, 0..) |c, j| {
            if (c == 0) continue;
            for (input, filtered[j..][0..input.len]) |x, *out| out.* = @mulAdd(f32, x, c, out.*);
        }
        const direct: hoa.Field = p.weight * @as(hoa.Field, @splat(m[0]));
        const once: hoa.Field = p.weight * @as(hoa.Field, @splat(m[1]));
        const twice: hoa.Field = p.weight * @as(hoa.Field, @splat(m[2]));
        const mask = self.ring.len - 1;
        const base = self.cursor + at + p.delay;
        for (filtered[0 .. input.len + 3], 0..) |x, i| {
            if (x == 0) continue;
            const dst = &self.ring[(base + i) & mask];
            const value: hoa.Field = @splat(x);
            if (m[0] != 0) dst.direct = @mulAdd(hoa.Field, direct, value, dst.direct);
            if (m[1] != 0) dst.low = @mulAdd(hoa.Field, once, value, dst.low);
            if (m[2] != 0) dst.low_twice = @mulAdd(hoa.Field, twice, value, dst.low_twice);
        }
    }
    fn sendPaths(self: *EarlyReflectionRenderer, paths_: *const [path_count]Path, input: []const f32, at: usize) void {
        for (paths_, self.materials) |*p, m| self.send(p, m, input, at);
    }
    fn groupSend(self: *EarlyReflectionRenderer, src: *const Source, samples: []const f32, at: usize) bool {
        var free: ?usize = null;
        var hit: ?usize = null;
        for (self.groups, 0..) |*g, i| {
            if (g.pos) |p| if (@reduce(.And, p == src.position)) {
                hit = i;
                break;
            };
            if (g.end == 0 and free == null) free = i;
        }
        const slot = hit orelse free orelse return false;
        const g = &self.groups[slot];
        if (hit == null) {
            g.pos = src.position;
            g.cached = src.paths;
        }
        g.first = if (g.end == 0) at else @min(at, g.first);
        g.end = @max(g.end, at + samples.len);
        const dest = self.group_audio[slot * self.block_limit + at ..][0..samples.len];
        for (dest, samples) |*d, x| d.* += x;
        self.pending_groups = true;
        return true;
    }
    fn flush(self: *EarlyReflectionRenderer) void {
        if (!self.pending_groups) return;
        for (self.groups, 0..) |*g, i| {
            if (g.end == 0) continue;
            const data = self.group_audio[i * self.block_limit ..][0..self.block_limit];
            var at = g.first;
            while (at < g.end) {
                const n = @min(max_slice, g.end - at);
                self.sendPaths(&g.cached, data[at..][0..n], at);
                at += n;
            }
            @memset(data[g.first..g.end], 0);
            g.first = 0;
            g.end = 0;
        }
        self.pending_groups = false;
    }
    pub fn emit(self: *EarlyReflectionRenderer, src: *Source, direction: V, samples: []const f32, at: usize) void {
        self.emitAt(src, direction, 1, samples, at);
    }
    pub fn emitAt(self: *EarlyReflectionRenderer, src: *Source, direction: V, radius: f32, samples: []const f32, at: usize) void {
        std.debug.assert(at + samples.len <= self.block_limit);
        if (samples.len == 0) return;
        const fresh = src.direction == null;
        if (fresh or !@reduce(.And, src.direction.? == direction) or src.radius != radius) {
            src.desired = position(direction, radius);
            src.direction = direction;
            src.radius = radius;
        }
        var off: usize = 0;
        while (off < samples.len) {
            // Each 32-frame epoch admits at most eight *scheduled moving*
            // sources by unique slot, plus a separate budget of twelve cold
            // starts. Both budgets survive short callbacks and lane reuse.
            const frame = self.phase_frames +% at +% off;
            const epoch = frame / max_slice;
            const n = @min(max_slice - frame % max_slice, samples.len - off);
            const part = samples[off..][0..n];
            const slot = @min(src.refresh_slot, update_slots - 1);
            const can_update = self.last_update[slot] != epoch;
            const scheduled = slot / refresh_per_quantum == epoch % refresh_phases;
            var active = false;
            for (part) |x| {
                if (x != 0) {
                    active = true;
                    break;
                }
            }
            if (!src.primed) {
                const quota = &self.cold[epoch % cold_history];
                if (quota.epoch != epoch) quota.* = .{ .epoch = epoch };
                // An already-deferred source can use its own reserved
                // scheduled slot even under continuous cold-start churn.
                // That slot then cannot perform a separate motion update.
                const reserve = src.entry_deferred and scheduled;
                if (!can_update or (quota.used == cold_per_quantum and !reserve)) {
                    // No synthetic geometry: direct sound proceeds; if this
                    // source was audible, ramp the first real wet arrivals.
                    src.entry_deferred = src.entry_deferred or active;
                    off += n;
                    continue;
                }
                if (quota.used < cold_per_quantum) quota.used += 1;
                self.last_update[slot] = epoch;
                src.paths = self.paths(src.desired);
                src.position = src.desired;
                src.primed = true;
                if (src.entry_deferred) src.entry_remaining = max_slice;
            } else if (can_update and src.transition.remaining == 0 and
                scheduled and
                !@reduce(.And, src.desired == src.position))
            {
                self.last_update[slot] = epoch;
                // Always coalesce newer metadata into desired while this
                // fade is live. Only one old/new pair can emit per source.
                src.transition.prior = src.paths;
                src.transition.remaining = max_slice;
                src.paths = self.paths(src.desired);
                src.position = src.desired;
            }

            if (src.transition.remaining != 0 or src.entry_remaining != 0) {
                var old_in: [max_slice]f32 = undefined;
                var new_in: [max_slice]f32 = undefined;
                const moving = src.transition.remaining != 0;
                for (part, 0..) |x, i| {
                    const entry_gain = 1 - @as(f32, @floatFromInt(src.entry_remaining -| (i + 1))) / max_slice;
                    const mix = if (moving) 1 - @as(f32, @floatFromInt(src.transition.remaining -| (i + 1))) / max_slice else 1;
                    const value = x * entry_gain;
                    new_in[i] = value * mix;
                    old_in[i] = value - new_in[i];
                }
                if (active) {
                    if (moving) self.sendPaths(&src.transition.prior, old_in[0..n], at + off);
                    self.sendPaths(&src.paths, new_in[0..n], at + off);
                }
                src.transition.remaining -|= n;
                src.entry_remaining -|= n;
            } else if (active and !self.groupSend(src, part, at + off)) self.sendPaths(&src.paths, part, at + off);
            off += n;
        }
    }
    pub fn receive(self: *EarlyReflectionRenderer, world_to_head: Quaternion, out: []hrtf.Stereo) void {
        self.flush();
        self.decoder.setPose(world_to_head);
        self.phase_frames +%= out.len;
        const mask = self.ring.len - 1;
        for (out) |*frame| {
            const f = &self.ring[self.cursor];
            // Delay, fixed world-space encoding and wall filters commute.
            // Sum their three coefficients before shared receiver filters.
            const delayed = f.direct + self.low_state.step(self.low, f.low) +
                self.twice_second.step(self.low, self.twice_first.step(self.low, f.low_twice));
            self.decoder.add(delayed, frame);
            f.* = .{};
            self.cursor = (self.cursor + 1) & mask;
        }
    }
};

test "orthogonal second images deduplicate while opposing wall orders stay independent" {
    const a = std.testing.allocator;
    var bank = try hrtf.Bank.analytic(48_000);
    defer bank.deinit(a);
    var early = try EarlyReflectionRenderer.init(a, &bank, 32);
    defer early.deinit(a);
    const paths_for_front = early.paths(.{ 1, 0, 0 });
    var opposing: usize = 0;
    var corner: usize = 0;
    for (specs, paths_for_front) |spec, path| {
        if ((spec.a == 0 and spec.b == 1) or (spec.a == 1 and spec.b == 0)) {
            opposing += 1;
            const length: f64 = if (spec.a == 0) 11.4 else 13.4;
            const delay: usize = @as(usize, @intFromFloat((length - 1) * 48000 / 343)) - 1;
            try std.testing.expectEqual(delay, path.delay);
            try std.testing.expectApproxEqAbs(@as(f32, if (spec.a == 0) -1 else 1), path.weight[3] / path.weight[0], 0.00001);
        }
        if ((spec.a == 0 and spec.b == 2) or (spec.a == 2 and spec.b == 0)) {
            corner += 1;
            const length: f64 = @sqrt(5.8 * 5.8 + 5.4 * 5.4);
            const delay: usize = @as(usize, @intFromFloat((length - 1) * 48000 / 343)) - 1;
            try std.testing.expectEqual(delay, path.delay);
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(5.4 / length)), path.weight[1] / path.weight[0], 0.00001);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), opposing);
    try std.testing.expectEqual(@as(usize, 1), corner);
}

test "wall shelf uses a fixed physical decay and expires exactly across sample rates" {
    var decay: [2]f32 = undefined;
    for ([_]u32{ 40_000, 80_000 }, &decay) |fs, *estimated| {
        const low = Low.init(fs, 3600);
        var filter: LowState = .{};
        const onset = filter.step(low, @as(hoa.Field, @splat(1)))[0];
        var response = onset;
        var area = onset;
        for (1..low.count) |i| {
            response = filter.step(low, zero_sh)[0];
            area += response;
            if (i == fs / 10_000) estimated.* = response / onset; // 100 microseconds
        }
        try std.testing.expectApproxEqAbs(@as(f32, 1), area, 0.00001);
        try std.testing.expectEqual(zero_sh, filter.step(low, zero_sh));
        try std.testing.expectEqual(zero_sh, filter.step(low, zero_sh));
    }
    const expected: f32 = @exp(-2 * std.math.pi * 3600 * 0.0001);
    for (decay) |ratio| try std.testing.expectApproxEqAbs(expected, ratio, 0.00001);
}

test "moving image sources give equivalent 32-sample fades across fragmented callbacks" {
    const a = std.testing.allocator;
    var bank = try hrtf.Bank.analytic(48_000);
    defer bank.deinit(a);
    const frames = 2048;
    var full: [frames]hrtf.Stereo = @splat(.{ 0, 0 });
    var split: [frames]hrtf.Stereo = @splat(.{ 0, 0 });
    for ([_]usize{ 32, 1 }, [_]*[frames]hrtf.Stereo{ &full, &split }) |chunk, output| {
        var early = try EarlyReflectionRenderer.init(a, &bank, 32);
        defer early.deinit(a);
        var s: Source = .{ .refresh_slot = 8 };
        const scratch: [32]f32 = @splat(0.125);
        var offset: usize = 0;
        while (offset < frames) : (offset += chunk) {
            if (offset < 64)
                early.emit(&s, if (offset < 32) .{ 1, 0, 0 } else .{ 0, 1, 0 }, scratch[0..chunk], 0);
            if (offset == 32) {
                try std.testing.expectEqual(V{ 0, 1, 0 }, s.position);
                try std.testing.expectEqual(@as(usize, 32) - chunk, s.transition.remaining);
            }
            early.receive(.identity, output[offset..][0..chunk]);
        }
    }
    var wanted: f64 = 0;
    var error_energy: f64 = 0;
    for (full, split) |x, y| for (x, y) |expected, got| {
        wanted += expected * expected;
        error_energy += (expected - got) * (expected - got);
    };
    try std.testing.expect(wanted > 0.000001);
    try std.testing.expect(error_energy / wanted < 0.00000001);
}
