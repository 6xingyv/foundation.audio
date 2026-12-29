const std = @import("std");

const Stereo = @import("../graph/format.zig").Stereo;

pub const stem_shift_ms: f32 = 64;
pub const stem_delay_ms: usize = 80;

/// Waveform-aligned overlap-add keeps tempo and pitch independent. The media
/// cursor follows the tempo; a grain's alignment never changes the timeline.
/// Retained lookahead goes back to the decoder path at handoff.
pub const Cursor = struct {
    const size = 8192;
    const Grain = struct { start: f64, pitch: f64 };
    buffer: [size]Stereo = undefined,
    written: u64 = 0,
    cache_floor: u64 = 0,
    primed: bool = true,
    media: f64 = 0,
    grain: ?Grain = null,
    previous: ?Grain = null,
    phase: usize = 0,
    hop: usize = 0,

    pub fn reset(self: *Cursor, offset: u64) void {
        self.written = 0;
        self.cache_floor = 0;
        self.primed = offset == 0;
        self.media = @floatFromInt(offset);
        self.grain = null;
        self.previous = null;
        self.phase = 0;
        self.hop = 0;
    }

    /// The decoder is already at this media position; no intro needs skipping.
    pub fn resetAt(self: *Cursor, frame: u64) void {
        self.reset(frame);
        self.written = frame;
        self.cache_floor = frame;
        self.primed = true;
    }

    pub fn position(self: *const Cursor) u64 {
        return @intFromFloat(self.media);
    }

    pub fn handoffPosition(self: *const Cursor) u64 {
        if (self.grain) |grain| return @intFromFloat(grain.start + @as(f64, @floatFromInt(self.phase)) * grain.pitch);
        if (self.previous) |grain| return @intFromFloat(grain.start + @as(f64, @floatFromInt(self.hop)) * grain.pitch);
        return self.position();
    }

    /// Advance over the unplayed intro before the first grain is rendered.
    pub fn prime(self: *Cursor, reader: anytype) bool {
        if (self.primed) return true;
        const start = self.position();
        const count: usize = @intCast(@min(start - self.written, size));
        self.written += reader.skipIncoming(count);
        self.cache_floor = self.written;
        self.primed = self.written == start;
        return self.primed;
    }

    pub fn next(self: *Cursor, reader: anytype, hop_frames: usize, tempo: f32, pitch: f32) !?Stereo {
        if (hop_frames == 0 or hop_frames > size / 4 or
            !std.math.isFinite(tempo) or tempo <= 0 or
            !std.math.isFinite(pitch) or pitch <= 0)
            return error.InvalidTimeStretch;
        const span = @as(f64, @floatFromInt(hop_frames)) *
            @max(2 * @as(f64, pitch) + 1, @as(f64, tempo) + @as(f64, pitch) + 1);
        if (span + 2 > size or !std.math.isFinite(self.media) or
            self.media < 0 or self.media + span >= @as(f64, @floatFromInt(std.math.maxInt(i64))))
            return error.TimeStretchOutsideHistory;
        if (self.hop != 0 and self.hop != hop_frames) self.clearPitchGrains();
        if (tempo == 1 and pitch == 1 and self.grain == null and self.previous == null) {
            const sample = try self.read(reader, self.media) orelse return null;
            self.media += 1;
            return sample;
        }
        self.hop = hop_frames;
        if (self.grain == null) {
            self.grain = .{
                .start = try self.alignGrain(reader, hop_frames, tempo, pitch),
                .pitch = pitch,
            };
        }
        const phase: f64 = @floatFromInt(self.phase);
        const now = self.grain.?;
        const x = try self.read(reader, now.start + phase * now.pitch) orelse return null;
        var result = x;
        if (self.previous) |previous| {
            const back = phase + @as(f64, @floatFromInt(hop_frames));
            const y = try self.read(reader, previous.start + back * previous.pitch) orelse return null;
            const mix: f32 = @floatCast(0.5 - 0.5 * @cos(std.math.pi * phase / @as(f64, @floatFromInt(hop_frames))));
            for (x, y, &result) |a, b, *output| output.* = b + (a - b) * mix;
        }
        self.phase += 1;
        self.media += tempo;
        if (self.phase == hop_frames) {
            self.phase = 0;
            self.previous = self.grain;
            self.grain = null;
        }
        return result;
    }

    /// Read the unpitched signal at the exact media timeline, without
    /// advancing it. This lets a caller ramp between dry and pitched sound
    /// while using one decoder and one set of lookahead samples.
    pub fn peekNominal(self: *Cursor, reader: anytype) !?Stereo {
        return self.read(reader, self.media);
    }

    pub fn clearPitchGrains(self: *Cursor) void {
        self.grain = null;
        self.previous = null;
        self.phase = 0;
        self.hop = 0;
    }

    fn alignGrain(self: *Cursor, reader: anytype, hop_frames: usize, tempo: f32, pitch: f32) !f64 {
        const previous = self.previous orelse return self.media;
        const hop: f64 = @floatFromInt(hop_frames);
        const overlap = hop_frames;
        const reference = previous.start + hop * previous.pitch;
        // At unity keep reading from the phase already established by the
        // stretch. Promotion uses this cursor rather than snapping to nominal.
        if (tempo == pitch and previous.pitch == pitch) return reference;
        const radius: i32 = @max(1, @as(i32, @intFromFloat(hop / 2)));
        // Start grains on actual samples at native pitch. Fractional reads
        // during every splice would attenuate high frequencies.
        const nominal = @round(self.media);
        const first = nominal - @as(f64, @floatFromInt(radius));
        const last = nominal + @as(f64, @floatFromInt(radius));
        const end = @max(reference + @as(f64, @floatFromInt(overlap)) * previous.pitch, last + @as(f64, @floatFromInt(overlap)) * pitch);
        if (!try self.fillTo(reader, @intFromFloat(end))) return nominal;
        const earliest: f64 = @floatFromInt(self.oldestCached());
        if (@min(nominal, reference) < earliest) return nominal;

        var best = nominal;
        var score = self.similarity(reference, previous.pitch, best, pitch, overlap);
        var shift: i32 = -radius;
        while (shift <= radius) : (shift += 4) {
            const candidate = nominal + @as(f64, @floatFromInt(shift));
            if (candidate < earliest) continue;
            const value = self.similarity(reference, previous.pitch, candidate, pitch, overlap) -
                0.01 * @as(f64, @floatFromInt(@abs(shift))) / @as(f64, @floatFromInt(radius));
            if (value > score) {
                best = candidate;
                score = value;
            }
        }
        const coarse = best;
        for ([_]i32{ -3, -2, -1, 1, 2, 3 }) |adjustment| {
            const candidate = coarse + @as(f64, @floatFromInt(adjustment));
            if (candidate < @max(first, earliest) or candidate > last) continue;
            const value = self.similarity(reference, previous.pitch, candidate, pitch, overlap) -
                0.01 * @abs(candidate - self.media) / @as(f64, @floatFromInt(radius));
            if (value > score) {
                best = candidate;
                score = value;
            }
        }
        return best;
    }

    fn similarity(self: *const Cursor, reference: f64, reference_pitch: f64, candidate: f64, pitch: f64, frames: usize) f64 {
        var dot: [2]f64 = @splat(0);
        var energy_a: [2]f64 = @splat(0);
        var energy_b: [2]f64 = @splat(0);
        var i: usize = 0;
        const stride = @max(2, frames / 60);
        while (i < frames) : (i += stride) {
            const t: f64 = @floatFromInt(i);
            const a = self.cached(reference + t * reference_pitch);
            const b = self.cached(candidate + t * pitch);
            const weight: f64 = @floatFromInt(@min(i + 1, frames - i));
            const mid_side_a = [_]f64{ a[0] + a[1], a[0] - a[1] };
            const mid_side_b = [_]f64{ b[0] + b[1], b[0] - b[1] };
            for (mid_side_a, mid_side_b, &dot, &energy_a, &energy_b) |x, y, *xy, *xx, *yy| {
                xy.* += weight * x * y;
                xx.* += weight * x * x;
                yy.* += weight * y * y;
            }
        }
        const mid = @sqrt(energy_a[0] * energy_b[0]);
        const side = @sqrt(energy_a[1] * energy_b[1]);
        const total = mid + side;
        if (total < 1e-12) return 0;
        // Give real side content a voice in the shared stereo alignment.
        const side_weight = @min(3, @sqrt(total / @max(side, 1e-12)));
        return (dot[0] + side_weight * dot[1]) / (mid + side_weight * side);
    }

    fn fillTo(self: *Cursor, reader: anytype, index: u64) !bool {
        var pulls: usize = 0;
        while (self.written <= index and pulls < 2048) : (pulls += 1) {
            const sample = try reader.readIncoming() orelse return false;
            self.buffer[@intCast(self.written % size)] = sample;
            self.written += 1;
        }
        return self.written > index;
    }

    fn read(self: *Cursor, reader: anytype, at: f64) !?Stereo {
        const index: u64 = @intFromFloat(at);
        const fractional = at != @as(f64, @floatFromInt(index));
        if (index < self.oldestCached() or !try self.fillTo(reader, index + @intFromBool(fractional))) return null;
        return self.cached(at);
    }

    fn oldestCached(self: *const Cursor) u64 {
        return @max(self.cache_floor, self.written -| size);
    }

    fn cached(self: *const Cursor, at: f64) Stereo {
        const index: u64 = @intFromFloat(at);
        const fraction: f32 = @floatCast(at - @as(f64, @floatFromInt(index)));
        const a = self.buffer[@intCast(index % size)];
        if (fraction == 0) return a;
        const b = self.buffer[@intCast((index + 1) % size)];
        return .{ a[0] + (b[0] - a[0]) * fraction, a[1] + (b[1] - a[1]) * fraction };
    }

    pub fn takeLookahead(self: *const Cursor, output: []f32) usize {
        const start = @max(self.handoffPosition(), self.oldestCached());
        const count: usize = @intCast(@min(self.written -| start, output.len / 2));
        for (0..count) |i| {
            const pcm = self.buffer[@intCast((start + i) % size)];
            output[2 * i] = pcm[0];
            output[2 * i + 1] = pcm[1];
        }
        return count * 2;
    }
};
