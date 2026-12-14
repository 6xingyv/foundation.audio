const std = @import("std");

const graph = @import("../graph/graph.zig");

const MatchedFade = @import("../transition/crossfade.zig").MatchedFade;
const dsp = @import("dsp.zig");
const Equalizer = @import("equalizer.zig").Equalizer;
const VocalWindow = @import("../transition/automix.zig").VocalWindow;
const MixStyle = @import("../transition/automix.zig").MixStyle;

pub const volume_port = 5;
pub const style_port = 6;

/// Input ports are outgoing PCM, incoming PCM, mix envelopes, and
/// discontinuity/AutoMix flags. This is the final PCM writer.
pub const TransitionMixer = struct {
    matched: MatchedFade = .{},

    pub fn process(self: *TransitionMixer, b: graph.Block) void {
        if (b.discontinuity) self.matched = .{};
        for (b.inputs[0], b.inputs[1], b.inputs[2], b.inputs[3], b.external[volume_port][0..b.frames], b.outputs[0], 0..) |outgoing, incoming, control, mode, volume, *output, i| {
            const mix = control[0];
            const gain = volume[0];
            if (mix < 0) {
                output.* = .{ outgoing[0] * gain, outgoing[1] * gain };
                continue;
            }
            if (b.external.len > style_port and i < b.external[style_port].len and
                MixStyle.read(@intFromFloat(b.external[style_port][i][0])) == .matched)
            {
                output.* = self.matched.apply(outgoing, incoming, mix, gain, b.format.sample_rate);
                continue;
            }
            if (mode[1] != 0) {
                output.* = dsp.autoMix(outgoing, incoming, mix, gain);
                continue;
            }
            output.* = .{
                dsp.crossfade(outgoing[0], incoming[0], mix) * gain,
                dsp.crossfade(outgoing[1], incoming[1], mix) * gain,
            };
        }
    }
};

pub const SeparatedMixer = struct {
    matched: MatchedFade = .{},
    lead_eq: Equalizer = .{},
    next_eq: Equalizer = .{},
    settings: *const std.atomic.Value(u32),
    dry_frames: @import("../atomic.zig").U64 = .init(0),
    separation: f32 = 0,
    voice_target: ?*const std.atomic.Value(u32) = null,
    voice_gain: f32 = 1,
    peak_gain: f32 = 1,

    pub fn process(self: *SeparatedMixer, b: graph.Block) void {
        const settings = self.settings.load(.acquire);
        self.lead_eq.configure(settings, b.format.sample_rate);
        self.next_eq.configure(settings, b.format.sample_rate);
        if (b.discontinuity) {
            self.lead_eq.reset();
            self.next_eq.reset();
            self.separation = 0;
            self.peak_gain = 1;
            self.matched = .{};
        }
        const fade_step = 1 / (@as(f32, @floatFromInt(b.format.sample_rate)) * 0.025);
        const peak_release = 1 / (@as(f32, @floatFromInt(b.format.sample_rate)) * 0.018);
        const target: f32 = if (self.voice_target) |level| @bitCast(level.load(.acquire)) else 1;
        var dry_frames: u64 = 0;
        for (0..b.frames) |i| {
            const progress = b.inputs[12][i][0];
            const mode = b.inputs[13][i][1];
            const gain = b.external[volume_port][i][0];
            const ready: f32 = if (mode > 1.5 and b.inputs[5][i][0] > 0.9 and b.inputs[11][i][0] > 0.9) 1 else 0;
            self.separation += std.math.clamp(ready - self.separation, -fade_step, fade_step);
            if (b.inputs[13][i][0] != 0) {
                self.lead_eq.reset();
                self.next_eq.reset();
            }
            self.voice_gain += std.math.clamp(target - self.voice_gain, -fade_step, fade_step);
            // Lane 0 is the isolated vocal. Adjust the time-aligned dry signal
            // by its delta to preserve the original mix exactly at unity.
            var a = b.inputs[4][i];
            var next = b.inputs[10][i];
            if (self.voice_gain != 1) {
                for (0..2) |side| {
                    a[side] += b.inputs[0][i][side] * (self.voice_gain - 1);
                    next[side] += b.inputs[6][i][side] * (self.voice_gain - 1);
                }
            }
            const split = mode > 1.5 and progress > 0 and progress < 1;
            if (split and ready == 0) dry_frames += 1;
            const style = MixStyle.read(@intFromFloat(b.inputs[14][i][0]));
            if (style == .matched and progress >= 0) {
                if (settings != 0) {
                    for (0..2) |side| {
                        a[side] = self.lead_eq.apply(a[side], side);
                        next[side] = self.next_eq.apply(next[side], side);
                    }
                }
                b.outputs[0][i] = self.matched.apply(a, next, progress, gain, b.format.sample_rate);
                continue;
            }
            const vocal_handoff = b.inputs[14][i][1] < 0;
            const weights = if (split) style.weights(progress, b.inputs[12][i][1], std.math.clamp(mode - 2, 0, 1), vocal_handoff) else undefined;
            var mixed: graph.Stereo = undefined;
            for (0..2) |side| {
                var lead = a[side];
                var following = next[side];
                var lead_weight: f32 = 1;
                var next_weight: f32 = 0;
                if (progress >= 0) {
                    const mix = std.math.clamp(progress, 0, 1);
                    if (split) {
                        // Leave headroom for the separately phased stems. A
                        // fixed envelope makes this independent of the PCM.
                        const reserve = 1 - 0.09 * dsp.smoothProgress(@min(mix, 1 - mix) * 8);
                        var separated_lead: f32 = 0;
                        var separated_next: f32 = 0;
                        inline for (0..4) |stem| {
                            const level = if (stem == 0) self.voice_gain else 1;
                            separated_lead += b.inputs[stem][i][side] * weights[0][stem] * level;
                            separated_next += b.inputs[6 + stem][i][side] * weights[1][stem] * level;
                        }
                        // Match the dry engine path while either inference lane is late.
                        const dry = dsp.smoothProgress(if (vocal_handoff)
                            VocalWindow.dryProgress(mix, std.math.clamp(mode - 2, 0, 1))
                        else
                            mix);
                        lead *= 1 - dry;
                        following *= dry;
                        lead += (separated_lead * reserve - lead) * self.separation;
                        following += (separated_next * reserve - following) * self.separation;
                        next_weight = 1;
                    } else if (mode != 0) {
                        next_weight = dsp.smoothProgress(mix);
                        lead_weight = 1 - next_weight;
                    } else {
                        lead_weight = @sqrt(1 - mix);
                        next_weight = @sqrt(mix);
                    }
                }
                if (settings != 0) {
                    lead = self.lead_eq.apply(lead, side);
                    following = self.next_eq.apply(following, side);
                }
                mixed[side] = (lead * lead_weight + following * next_weight) * gain;
            }
            if (split or self.peak_gain < 1) {
                // A single gain for both channels preserves the stereo image
                // when separately reconstructed stems produce a new peak.
                self.peak_gain = @min(1, self.peak_gain + peak_release);
                const peak = @max(@abs(mixed[0]), @abs(mixed[1]));
                if (peak > 0.995) self.peak_gain = @min(self.peak_gain, 0.995 / peak);
                for (&mixed) |*sample| sample.* *= self.peak_gain;
            }
            b.outputs[0][i] = mixed;
        }
        if (dry_frames != 0) _ = self.dry_frames.fetchAdd(dry_frames, .monotonic);
    }
};
