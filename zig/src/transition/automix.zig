const std = @import("std");

const Automation = @import("../graph/automation.zig").Automation;
const smoothProgress = @import("../graph/automation.zig").smoothProgress;
const max_stem_shift = @import("../nodes/time_stretch.zig").stem_shift_ms;

pub const Track = struct {
    bpm: ?f32 = null,
    key: ?u4 = null,
    first_beat_ms: u32 = 0,
    cue_ms: ?u32 = null,

    pub fn withAnalysis(self: Track, values: []const i32) Track {
        var merged = self;
        // Zero is an explicit native-speed decision from the planner.
        if (values[0] == 0) merged.bpm = null;
        if (values[0] >= 4500 and values[0] <= 24000) {
            merged.bpm = @as(f32, @floatFromInt(values[0])) / 100;
            merged.first_beat_ms = @intCast(@max(0, values[2]));
        }
        if (values[1] >= 0 and values[1] < 12) merged.key = @intCast(values[1]);
        if (values[3] >= 0) merged.cue_ms = @intCast(values[3]);
        return merged;
    }

    pub fn read(decoder: anytype) Track {
        const bpm_text = decoder.tag("TBPM") orelse decoder.tag("BPM") orelse "";
        const bpm = std.fmt.parseFloat(f32, bpm_text) catch 0;
        const first = std.fmt.parseInt(u32, decoder.tag("BEAT_OFFSET_MS") orelse "0", 10) catch 0;
        const key = decoder.tag("INITIALKEY") orelse decoder.tag("KEY") orelse "";
        return .{
            .bpm = if (std.math.isFinite(bpm) and bpm >= 45 and bpm <= 240) bpm else null,
            .key = parseKey(key),
            .first_beat_ms = first,
        };
    }

    fn parseKey(name: []const u8) ?u4 {
        if (name.len == 0) return null;
        var pitch: u8 = switch (std.ascii.toUpper(name[0])) {
            'C' => 0,
            'D' => 2,
            'E' => 4,
            'F' => 5,
            'G' => 7,
            'A' => 9,
            'B' => 11,
            else => return null,
        };
        if (name.len > 1 and name[1] == '#') pitch += 1;
        if (name.len > 1 and (name[1] == 'b' or std.mem.startsWith(u8, name[1..], "♭"))) pitch += 11;
        return @intCast(pitch % 12);
    }
};

pub const Schedule = struct {
    pub const max_fade_seconds: u64 = 9;
    pub const max_handoff_seconds: u64 = 61;
    const max_explicit_fade_seconds: u64 = 16;
    const max_entry_ms = 30000;
    start: u64,
    end: u64,
    early: bool = false,
    recovered: bool = false,
    incoming_offset: u64,
    tempo: Automation,
    tempo_release: Automation,
    outgoing_tempo: Automation,
    pitch: Automation,

    pub fn plan(sample_rate: u32, end: u64, fade: u64, lead: Track, next: Track) Schedule {
        // A sung ending can require a much shorter fade than the configured
        // default. Use the same 40 ms cue floor as an explicit handoff.
        const minimum = @as(u64, sample_rate) / 25;
        const max_fade = @max(fade, @min(end / 2, @as(u64, sample_rate) * max_fade_seconds));
        const suggested: ?u64 = if (lead.cue_ms) |ms| @as(u64, ms) * sample_rate / 1000 else null;
        const exact = if (suggested) |at|
            if (at < end and end - at >= minimum and end - at <= max_fade) at else null
        else
            null;
        const rate_ratio = if (lead.bpm != null and next.bpm != null) lead.bpm.? / next.bpm.? else 1;
        const stretch = rate_ratio != 1 and rate_ratio >= 0.94 and rate_ratio <= 1.06;
        const nominal = end -| if (stretch) fade else @min(fade, @as(u64, sample_rate) * 5 / 4);
        const target = exact orelse nominal;
        const rate: f64 = @floatFromInt(sample_rate);
        var start = target;
        if (stretch) {
            const bpm = lead.bpm.?;
            const period: u64 = @intFromFloat(rate * 60 / @as(f64, bpm));
            const beat: u64 = @as(u64, lead.first_beat_ms) * sample_rate / 1000;
            if (exact == null and target >= beat) {
                const aligned = beat + (target - beat + period / 2) / period * period;
                if (aligned < end and end - aligned >= fade / 2) start = aligned;
            }
        }
        const tempo = if (stretch) rate_ratio else 1;
        const length = end - start;
        const midpoint = start + length * 45 / 100;
        const release = start + length * 82 / 100;
        const middle_speed = @sqrt(tempo);
        const entry_ms = if (next.cue_ms) |ms| @min(ms, max_entry_ms) else if (stretch) @min(next.first_beat_ms, 1000) else 0;
        const offset = @as(u64, entry_ms) * sample_rate / 1000;
        return .{
            .start = start,
            .end = end,
            .incoming_offset = offset,
            .tempo = .{ .start = start, .end = midpoint, .from = tempo, .to = middle_speed },
            .tempo_release = .{ .start = midpoint, .end = release, .from = middle_speed, .to = 1 },
            .outgoing_tempo = .{ .start = start, .end = midpoint, .from = 1, .to = 1 / middle_speed },
            .pitch = .{ .start = start, .end = end, .from = 1, .to = 1 },
        };
    }

    pub fn handoff(sample_rate: u32, track_end: u64, start_ms: u32, end_ms: u32, entry_ms: u32) ?Schedule {
        const start = @as(u64, start_ms) * sample_rate / 1000;
        const end = @as(u64, end_ms) * sample_rate / 1000;
        if (end >= track_end or end <= start or end - start < sample_rate / 25 or
            end - start > @as(u64, sample_rate) * max_explicit_fade_seconds or
            track_end - start > @as(u64, sample_rate) * max_handoff_seconds or entry_ms > max_entry_ms) return null;
        const unity: Automation = .{ .start = start, .end = end, .from = 1, .to = 1 };
        return .{
            .start = start,
            .end = end,
            .early = true,
            .incoming_offset = @as(u64, entry_ms) * sample_rate / 1000,
            .tempo = unity,
            .tempo_release = unity,
            .outgoing_tempo = unity,
            .pitch = unity,
        };
    }

    // Recover at the first playable frame. The incoming cursor already
    // points at the selected pickup; never rewind it or wait for file padding.
    pub fn recoverLate(self: *Schedule, frame: u64, track_end: u64, rate: u32) bool {
        if (!self.early or frame < self.start or frame >= track_end) return false;
        if (frame - self.start <= rate / 12 and self.end -| frame >= rate / 40) return false;
        const minimum = @min(self.end - self.start, rate / 4);
        self.recovered = true;
        self.start = frame;
        self.end = @min(track_end, @max(self.end, frame + minimum));
        self.early = self.end < track_end;
        return true;
    }

    pub fn incomingSpeed(self: Schedule, frame: u64) f32 {
        return if (frame < self.tempo_release.start) self.tempo.value(frame, true) else self.tempo_release.value(frame, true);
    }

    pub fn outgoingSpeed(self: Schedule, frame: u64) f32 {
        return self.outgoing_tempo.value(frame, true);
    }
};

pub const MixStyle = enum(i32) {
    blend = 0,
    bass_swap = 1,
    percussion = 2,
    drum_loop = 3,
    quiet_intro = 4,
    matched = 5,

    pub const stride = 100000;

    pub fn read(word: i32) MixStyle {
        return switch (@divTrunc(word, stride)) {
            1 => .bass_swap,
            2 => .percussion,
            3 => .drum_loop,
            4 => .quiet_intro,
            5 => .matched,
            else => .blend,
        };
    }

    pub fn usesOriginalPcm(self: MixStyle) bool {
        return self == .quiet_intro or self == .matched;
    }

    pub fn needsStems(self: MixStyle) bool {
        return self == .percussion or self == .drum_loop;
    }

    pub fn weights(self: MixStyle, progress: f32, bed: f32, voice: f32, vocal_handoff: bool) [2][4]f32 {
        return switch (self) {
            .blend, .quiet_intro, .matched => .{ .{ 1 - voice, 1 - bed, 1 - bed, 1 - bed }, .{ voice, bed, bed, bed } },
            .bass_swap => blk: {
                const drums = smoothProgress((progress - 0.06) / 0.78);
                const bass = smoothProgress((progress - 0.44) / 0.20);
                break :blk .{ .{ 1 - voice, 1 - drums, 1 - bass, 1 - bed }, .{ voice, drums, bass, bed } };
            },
            .percussion, .drum_loop => blk: {
                // The mixer can carry the rhythm while the harmonic
                // foreground switches once. The pitched stems never stack.
                const drums = smoothProgress((progress - 0.04) / 0.92);
                const harmonic = if (vocal_handoff) bed else progress;
                const lead_bass = 1 - smoothProgress((harmonic - 0.23) / 0.30);
                const next_bass = smoothProgress((harmonic - 0.53) / 0.20);
                const lead_melody = 1 - smoothProgress((harmonic - 0.33) / 0.22);
                const next_melody = smoothProgress((harmonic - 0.55) / 0.23);
                break :blk .{ .{ 1 - voice, 1 - drums, lead_bass, lead_melody }, .{ voice, drums, next_bass, next_melody } };
            },
        };
    }

    pub fn mixProgress(self: MixStyle, progress: f32, seconds: f32) f32 {
        if (self != .quiet_intro) return progress;
        // Run the intro under the old song, then transfer the foreground
        // during the final second instead of fading into a quiet leader.
        const foreground = std.math.clamp(1 - (1 - progress) * seconds, 0, 1);
        // The mixer applies smoothProgress once more. 0.34 yields a
        // 22% incoming gain after that curve. Ramp across the pickup.
        const preview = 0.34 * smoothProgress(progress * seconds / std.math.clamp(seconds - 1, 0.45, 3));
        return preview + (1 - preview) * foreground;
    }
};

pub fn accompanimentTiming(word: i32, frames: u64, rate: u32, progress: f32) [2]f32 {
    const ratio = @rem(word, MixStyle.stride);
    if (ratio < 9200 or ratio > 10800) return .{ 0, 0 };
    const delta = @as(f32, @floatFromInt(ratio - 10000)) / 10000;
    const duration_ms = @as(f32, @floatFromInt(frames)) * 1000 / @as(f32, @floatFromInt(rate));
    const p = std.math.clamp(progress, 0, 1);
    const drift_limit = max_stem_shift / 0.75;
    const drift = std.math.clamp(delta * duration_ms * 0.5, -drift_limit, drift_limit);
    // Share the tempo correction while the beats overlap, then converge
    // smoothly to the unmodified source clocks before handoff.
    const release = 1 - smoothProgress((p - 0.68) / 0.32);
    const offset = drift * p * release;
    return .{ -offset, offset };
}

pub const VocalWindow = struct {
    start: f32,
    end: f32,

    pub fn read(hints: [10]i32) ?VocalWindow {
        // Tempo-neutral analysis hints use a negative beat offset to signal
        // the handoff window. Existing native beat timestamps are nonnegative.
        if (hints[0] != 0 or hints[4] != 0 or hints[2] >= 0) return null;
        const start = -1 - @as(i64, hints[2]);
        const end = hints[6];
        if (start < 0 or end <= start or end > 10000) return null;
        return .{
            .start = @as(f32, @floatFromInt(start)) / 10000,
            .end = @as(f32, @floatFromInt(end)) / 10000,
        };
    }

    pub fn at(self: VocalWindow, progress: f32) f32 {
        return smoothProgress((progress - self.start) / (self.end - self.start));
    }

    pub fn dryProgress(progress: f32, vocal_gain: f32) f32 {
        return 0.55 * progress + 0.45 * vocal_gain;
    }

    pub fn bedAt(self: VocalWindow, progress: f32) f32 {
        const handoff = 0.55;
        // Keep the outgoing accompaniment under the first incoming line.
        // Both envelopes have a smooth join at the end of the vocal swap.
        if (progress <= self.end) return handoff * smoothProgress(progress / self.end);
        return handoff + (1 - handoff) * smoothProgress((progress - self.end) / (1 - self.end));
    }
};
