const std = @import("std");
const fft = @import("fft.zig");

/// Read-only power of the 30–300, 300–3500 and >3500 Hz output bands.
/// The audio callback owns all filter/window state. Readers only load atomic snapshots.
pub const Power = extern struct { low: f32 = 0, mid: f32 = 0, high: f32 = 0, sequence: u32 = 0 };
pub const Demand = struct {
    const grace_ms = 500;
    // The zero-initialized value means no request. Encoding now+1 keeps time
    // zero usable; skipping the wrapping value costs at most one ms.
    requested: std.atomic.Value(u32) = .init(0),

    pub fn request(self: *Demand, now: u32) void {
        self.requested.store(if (now == std.math.maxInt(u32)) now else now + 1, .release);
    }

    pub fn fresh(now: u32, at: u32) bool {
        const elapsed: i32 = @bitCast(now -% at);
        // A producer and reader sample "now" separately. A request recorded
        // after this callback's timestamp is still fresh, not expired.
        return elapsed > -grace_ms and elapsed < grace_ms;
    }

    pub fn active(self: *Demand, now: u32) bool {
        const last = self.requested.load(.acquire);
        if (last == 0) return false;
        if (fresh(now, last -% 1)) return true;
        // Retire expired leases; an ancient timestamp should not become a
        // new request when the callback's millisecond clock wraps.
        _ = self.requested.cmpxchgStrong(last, 0, .acq_rel, .acquire);
        return false;
    }
};

pub const OutputSpectrum = struct {
    const Slot = struct {
        sequence: std.atomic.Value(u32) = .init(0),
        at: std.atomic.Value(u32) = .init(0),
        values: [3]std.atomic.Value(u32) = .{ .init(0), .init(0), .init(0) },
    };
    const default_rate = 48000;
    visual: VisualSpectrum = .{},
    demand: Demand = .{},
    active: bool = false,
    rate: u32 = default_rate,
    dc: f32 = @exp(-2.0 * std.math.pi * 30.0 / 48000.0),
    bass: f32 = 1.0 - @exp(-2.0 * std.math.pi * 300.0 / 48000.0),
    treble: f32 = 1.0 - @exp(-2.0 * std.math.pi * 3500.0 / 48000.0),
    history: [128]Slot = @splat(.{}),
    reset_version: std.atomic.Value(u32) = .init(0),
    clock_ms: u32 = 0,
    previous: [2]f32 = .{ 0, 0 },
    dc_state: [2]f32 = .{ 0, 0 },
    bass_state: [2]f32 = .{ 0, 0 },
    treble_state: [2]f32 = .{ 0, 0 },
    sum: [3]f64 = .{ 0, 0, 0 },
    frames: u32 = 0,
    version: std.atomic.Value(u32) = .init(0),
    power: [3]std.atomic.Value(u32) = .{ .init(0), .init(0), .init(0) },

    pub fn begin(self: *OutputSpectrum, now: u32, playing: bool) bool {
        const enabled = playing and self.demand.active(now);
        if (self.active != enabled) self.resetMeter();
        self.active = enabled;
        return enabled;
    }

    pub fn request(self: *OutputSpectrum, now: u32) void {
        self.demand.request(now);
    }

    pub fn readRequestedPower(self: *const OutputSpectrum, now: u32, target: u32) Power {
        const latest = self.version.load(.seq_cst) & ~@as(u32, 1);
        if (latest == 0) return .{};
        const last = self.history[(latest / 2) % self.history.len].at.load(.seq_cst);
        if (!Demand.fresh(now, last)) return .{};
        return self.readAt(target);
    }

    pub fn configureRate(self: *OutputSpectrum, rate: u32) void {
        if (rate == self.rate) return;
        self.rate = rate;
        const hz: f32 = @floatFromInt(rate);
        self.dc = @exp(-2.0 * std.math.pi * 30.0 / hz);
        self.bass = 1.0 - @exp(-2.0 * std.math.pi * 300.0 / hz);
        self.treble = 1.0 - @exp(-2.0 * std.math.pi * 3500.0 / hz);
        self.reset();
    }
    pub fn reset(self: *OutputSpectrum) void {
        self.visual.reset();
        self.resetMeter();
    }
    fn resetMeter(self: *OutputSpectrum) void {
        self.previous = .{ 0, 0 };
        self.dc_state = .{ 0, 0 };
        self.bass_state = .{ 0, 0 };
        self.treble_state = .{ 0, 0 };
        self.sum = .{ 0, 0, 0 };
        self.frames = 0;
        self.reset_version.store(self.version.load(.seq_cst) +% 2, .seq_cst);
        self.publish(.{ 0, 0, 0 });
    }
    pub fn consume(self: *OutputSpectrum, left: f32, right: f32) void {
        // Separate channel energies preserve opposite-phase stereo. No PCM is modified.
        for ([_]f32{ left, right }, 0..) |sample, channel| {
            const input = if (std.math.isFinite(sample)) sample else 0;
            const high = self.dc * (self.dc_state[channel] + input - self.previous[channel]);
            self.previous[channel] = input;
            self.dc_state[channel] = high;
            self.bass_state[channel] += self.bass * (high - self.bass_state[channel]);
            self.treble_state[channel] += self.treble * (high - self.treble_state[channel]);
            const bands = [_]f32{ self.bass_state[channel], self.treble_state[channel] - self.bass_state[channel], high - self.treble_state[channel] };
            for (bands, 0..) |value, band| self.sum[band] += @as(f64, value) * value;
        }
        self.frames += 1;
        if (self.frames >= @max(1, self.rate / 50)) {
            var result: [3]f32 = undefined;
            for (0..3) |band| result[band] = @floatCast(self.sum[band] / @as(f64, @floatFromInt(self.frames * 2)));
            self.publish(result);
            self.sum = .{ 0, 0, 0 };
            self.frames = 0;
        }
    }
    fn publish(self: *OutputSpectrum, values: [3]f32) void {
        _ = self.version.fetchAdd(1, .seq_cst);
        for (values, 0..) |value, band| self.power[band].store(@bitCast(value), .seq_cst);
        _ = self.version.fetchAdd(1, .seq_cst);
        const sequence = self.version.load(.seq_cst);
        const slot = &self.history[(sequence / 2) % 128];
        slot.sequence.store(sequence | 1, .seq_cst);
        slot.at.store(self.clock_ms, .seq_cst);
        for (values, 0..) |value, band| slot.values[band].store(@bitCast(value), .seq_cst);
        slot.sequence.store(sequence, .seq_cst);
    }
    /// Select history by audible time; never wait for the realtime writer.
    pub fn readAt(self: *const OutputSpectrum, target_ms: u32) Power {
        const newest = self.version.load(.seq_cst) & ~@as(u32, 1);
        const cutoff = self.reset_version.load(.seq_cst);
        for (0..128) |age| {
            const sequence = newest -% (@as(u32, @intCast(age)) * 2);
            if (sequence == 0 or @as(i32, @bitCast(sequence -% cutoff)) < 0) break;
            const slot = &self.history[(sequence / 2) % 128];
            if (slot.sequence.load(.seq_cst) != sequence) continue;
            const at = slot.at.load(.seq_cst);
            const result: Power = .{ .low = @bitCast(slot.values[0].load(.seq_cst)), .mid = @bitCast(slot.values[1].load(.seq_cst)), .high = @bitCast(slot.values[2].load(.seq_cst)), .sequence = sequence };
            if (slot.sequence.load(.seq_cst) != sequence) continue;
            if (@as(i32, @bitCast(target_ms -% at)) >= 0) return result;
        }
        return .{};
    }
    pub fn read(self: *const OutputSpectrum) Power {
        // Bounded retries: a UI/analysis reader never waits on the realtime callback.
        for (0..3) |_| {
            const before = self.version.load(.seq_cst);
            if (before & 1 != 0) continue;
            const result: Power = .{ .low = @bitCast(self.power[0].load(.seq_cst)), .mid = @bitCast(self.power[1].load(.seq_cst)), .high = @bitCast(self.power[2].load(.seq_cst)), .sequence = before };
            if (before == self.version.load(.seq_cst)) return result;
        }
        return .{};
    }
};

fn sine(hz: f32, opposite: bool) Power {
    var spectrum: OutputSpectrum = .{};
    for (0..9600) |frame| {
        const sample = @sin(2.0 * std.math.pi * hz * @as(f32, @floatFromInt(frame)) / 48000.0) * 0.25;
        spectrum.consume(sample, if (opposite) -sample else sample);
    }
    return spectrum.read();
}
test "output frequency bands discriminate bass vocals and treble" {
    const low = sine(80, false);
    const mid = sine(1000, false);
    const high = sine(8000, false);
    try std.testing.expect(low.low > low.mid * 3 and low.low > low.high * 3);
    try std.testing.expect(mid.mid > mid.low * 2 and mid.mid > mid.high * 2);
    try std.testing.expect(high.high > high.low * 3 and high.high > high.mid * 2);
}
test "opposite phase stereo does not cancel spectrum" {
    try std.testing.expectApproxEqAbs(sine(80, false).low, sine(80, true).low, 0.00001);
}
test "silence reset and invalid samples do not retain stale energy" {
    var spectrum: OutputSpectrum = .{};
    for (0..1920) |_| spectrum.consume(0.2, -0.2);
    spectrum.reset();
    try std.testing.expectEqual(@as(f32, 0), spectrum.read().low);
    for (0..9600) |_| spectrum.consume(0, std.math.nan(f32));
    const quiet = spectrum.read();
    try std.testing.expect(quiet.low == 0 and quiet.mid == 0 and quiet.high == 0);
}
test "presentation history selects past windows and discards pre-seek samples" {
    var spectrum: OutputSpectrum = .{};
    spectrum.clock_ms = 100;
    spectrum.publish(.{ 0.1, 0.2, 0.3 });
    spectrum.clock_ms = 120;
    spectrum.publish(.{ 0.4, 0.5, 0.6 });
    try std.testing.expectEqual(@as(f32, 0.1), spectrum.readAt(110).low);
    try std.testing.expectEqual(@as(f32, 0.4), spectrum.readAt(125).low);
    spectrum.reset();
    try std.testing.expectEqual(@as(u32, 0), spectrum.readAt(110).sequence);
}

/// Separate from the public linear stereo meter. Only collect mono PCM while
/// a visualizer is polling. The reader does all FFT and normalization work.
pub const VisualSpectrum = struct {
    const Word = std.atomic.Value(u32);
    const Slot = struct {
        stamp: Word = .init(0),
        time: Word = .init(0),
        rate: Word = .init(0),
        samples: [fft.fft_size]Word = undefined,
    };
    slots: [16]Slot = @splat(.{}),
    latest: Word = .init(0),
    cutoff: Word = .init(0),
    demand: Demand = .{},
    visual_epoch: Word = .init(0),
    visual_render_epoch: Word = .init(0),
    cursor: usize = 0,
    active: bool = false,

    pub fn reset(self: *VisualSpectrum) void {
        self.cursor = 0;
        self.cutoff.store(self.latest.load(.monotonic), .release);
    }

    pub fn cancelRequest(self: *VisualSpectrum) void {
        // Host control lane owns request/cancel order; only render may
        // discard a partial sample window and publish its cutoff.
        self.demand.requested.store(0, .release);
        _ = self.visual_epoch.fetchAdd(1, .release);
    }

    pub fn begin(self: *VisualSpectrum, now: u32, playing: bool) bool {
        if (@import("builtin").os.tag == .ios) {
            const epoch = self.visual_epoch.load(.acquire);
            if (self.visual_render_epoch.load(.monotonic) != epoch) {
                self.reset();
                self.visual_render_epoch.store(epoch, .release);
            }
        }
        const enabled = playing and self.demand.active(now);
        if (!enabled and self.active) self.reset();
        self.active = enabled;
        return enabled;
    }

    pub fn capture(self: *VisualSpectrum, left: f32, right: f32, rate: u32, now: u32) void {
        const seq = self.latest.load(.monotonic) +% 2;
        const slot = &self.slots[(seq / 2) % self.slots.len];
        if (self.cursor == 0) slot.stamp.store(seq | 1, .release);
        const sample = (left + right) * 0.5;
        slot.samples[self.cursor].store(if (std.math.isFinite(sample)) @bitCast(sample) else 0, .release);
        self.cursor += 1;
        if (self.cursor == fft.fft_size) {
            self.cursor = 0;
            slot.time.store(now, .monotonic);
            slot.rate.store(rate, .monotonic);
            slot.stamp.store(seq, .release);
            self.latest.store(seq, .release);
        }
    }

    pub fn request(self: *VisualSpectrum, now: u32) void {
        self.demand.request(now);
    }

    pub fn read(self: *VisualSpectrum, now: u32, target: u32) Power {
        self.request(now);
        return self.readRequestedPower(now, target);
    }

    pub fn readRequestedPower(self: *const VisualSpectrum, now: u32, target: u32) Power {
        if (@import("builtin").os.tag == .ios and
            self.visual_render_epoch.load(.acquire) != self.visual_epoch.load(.acquire)) return .{};
        const latest = self.latest.load(.acquire);
        const last = self.slots[(latest / 2) % self.slots.len].time.load(.acquire);
        if (!Demand.fresh(now, last)) return .{};
        const cutoff = self.cutoff.load(.acquire);
        for (0..self.slots.len) |age| {
            const seq = latest -% (2 * @as(u32, @intCast(age)));
            if (@as(i32, @bitCast(seq -% cutoff)) <= 0) break;
            const slot = &self.slots[(seq / 2) % self.slots.len];
            if (slot.stamp.load(.acquire) != seq) continue;
            if (@as(i32, @bitCast(target -% slot.time.load(.monotonic))) < 0) continue;
            var data: [fft.fft_size]fft.Complex = undefined;
            const rate = slot.rate.load(.monotonic);
            for (&data, &slot.samples) |*bin, *cell| bin.* = .init(@bitCast(cell.load(.acquire)), 0);
            if (slot.stamp.load(.acquire) != seq or rate == 0) continue;
            fft.transform(&data, false);
            const end = fft.fft_size / 2;
            var bounds: [4]usize = undefined;
            for (&bounds, [_]usize{ 20, 300, 3500, 23000 }) |*bin, hz| {
                bin.* = std.math.clamp(hz * fft.fft_size / rate, 1, end - 1);
            }
            var total: f64 = 0;
            var bands = [3]f64{ 0, 0, 0 };
            for (data[0..end], 0..) |bin, i| {
                const energy = bin.re * bin.re + bin.im * bin.im;
                total += energy;
                if (i >= bounds[0] and i < bounds[3]) {
                    const band: usize = if (i < bounds[1]) 0 else if (i < bounds[2]) 1 else 2;
                    bands[band] += energy;
                }
            }
            if (self.cutoff.load(.acquire) != cutoff) return .{};
            if (total <= 1 or !std.math.isFinite(total)) return .{ .sequence = seq };
            const scale = @log10(total) / (6 * total);
            var levels: [3]f32 = undefined;
            for (&levels, bands) |*out, band| out.* = @floatCast(@min(1.0, band * scale));
            return .{ .low = levels[0], .mid = levels[1], .high = levels[2], .sequence = seq };
        }
        return .{};
    }
};

test "visual spectrum weights FFT shares by overall loudness and selects audible windows" {
    var visual: VisualSpectrum = .{};
    try std.testing.expect(!visual.begin(100, true));
    _ = visual.read(100, 100);
    try std.testing.expect(visual.begin(101, true));
    for (0..fft.fft_size) |i| {
        const phase = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / fft.fft_size;
        const sample = 0.25 * @sin(phase * 4) + 0.125 * @sin(phase * 40);
        visual.capture(sample, sample, 48000, 120);
    }
    for (0..fft.fft_size) |_| visual.capture(0.5, -0.5, 48000, 165);
    try std.testing.expectEqual(@as(u32, 0), visual.read(170, 119).sequence);
    const mixed = visual.read(170, 150);
    const intensity = @log10(@as(f32, 81920)) / 6;
    try std.testing.expectApproxEqAbs(0.8 * intensity, mixed.low, 0.00001);
    try std.testing.expectApproxEqAbs(0.2 * intensity, mixed.mid, 0.00001);
    try std.testing.expect(mixed.high < 0.00001);
    const silent = visual.read(170, 165);
    try std.testing.expect(silent.sequence != mixed.sequence and silent.low == 0 and silent.mid == 0 and silent.high == 0);
    try std.testing.expect(!visual.begin(700, true));
    try std.testing.expectEqual(@as(u32, 0), visual.read(700, 700).sequence);
}

test "power and visual spectrum have independent request leases and clear on stop" {
    var spectrum: OutputSpectrum = .{};
    try std.testing.expect(!spectrum.begin(0, true));
    spectrum.request(0);
    try std.testing.expect(spectrum.begin(0, true));
    try std.testing.expect(!spectrum.visual.begin(0, true));
    spectrum.clock_ms = 20;
    for (0..960) |i| {
        const phase = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / 480;
        const value = 0.5 * @sin(phase);
        spectrum.consume(value, value);
    }
    spectrum.request(20);
    try std.testing.expect(spectrum.readRequestedPower(20, 20).low > 0);
    _ = spectrum.visual.read(499, 499);
    try std.testing.expect(!spectrum.begin(520, true));
    try std.testing.expect(spectrum.visual.begin(520, true));
    try std.testing.expectEqual(@as(f32, 0), spectrum.readRequestedPower(521, 521).low);
    try std.testing.expect(!spectrum.visual.begin(522, false));
    try std.testing.expect(!spectrum.begin(522, false));
}

test "spectrum demand expires across monotonic timestamp wrap" {
    var demand: Demand = .{};
    demand.request(std.math.maxInt(u32));
    try std.testing.expect(demand.active(0));
    try std.testing.expect(!demand.active(500));
    try std.testing.expect(!demand.active(std.math.maxInt(u32)));
}

test "a request racing ahead of the render timestamp is not expired" {
    var demand: Demand = .{};
    demand.request(103);
    try std.testing.expect(demand.active(100));
    try std.testing.expect(demand.active(104));
    try std.testing.expect(!demand.active(603));
}
