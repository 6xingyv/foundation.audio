const std = @import("std");

const graph = @import("../graph/graph.zig");

const MatchedFade = @import("../transition/crossfade.zig").MatchedFade;
const dsp = @import("dsp.zig");
const Equalizer = @import("equalizer.zig").Equalizer;
const presentation_state = @import("program_presentation.zig");
const VocalWindow = @import("../transition/automix.zig").VocalWindow;
const MixStyle = @import("../transition/automix.zig").MixStyle;

pub const volume_port = 5;
pub const style_port = 6;

/// Input ports are outgoing PCM, incoming PCM, mix envelopes, and
/// discontinuity/AutoMix flags. This is the final PCM writer.
pub const TransitionMixer = struct {
    matched: MatchedFade = .{},
    presentation: ?*const presentation_state.Context = null,
    next_identity: u32 = 0,

    pub fn process(self: *TransitionMixer, b: graph.Block) void {
        if (b.discontinuity) {
            self.matched = .{};
            self.next_identity = 0;
        }
        const context = if (b.inputs.len == 5) self.presentation else null;
        const routed = if (context) |present| present.state != null else false;
        var routes: [graph.block_frames]graph.Stereo = undefined;
        if (context) |present| {
            for (routes[0..b.frames], b.inputs[4]) |*route, raw| {
                route.* = raw;
                if (!present.accepts(raw[1])) route[1] = 0;
            }
        }
        var lead: [graph.block_frames]graph.Stereo = undefined;
        var next: [graph.block_frames]graph.Stereo = undefined;
        if (routed) context.?.render(b, routes[0..b.frames], b.inputs[0], b.inputs[1], lead[0..b.frames], next[0..b.frames]);
        const outgoing_pcm = if (routed) lead[0..b.frames] else b.inputs[0];
        const incoming_pcm = if (routed) next[0..b.frames] else b.inputs[1];
        for (outgoing_pcm, incoming_pcm, b.inputs[2], b.inputs[3], b.external[volume_port][0..b.frames], b.outputs[0], 0..) |outgoing, incoming, control, mode, volume, *output, i| {
            const cancelled = if (context) |present| !present.accepts(b.inputs[4][i][1]) else false;
            const mix = if (cancelled) -1 else control[0];
            const identity = if (context != null and mix >= 0) presentation_state.laneIdentity(routes[i][1]) else 0;
            if (identity != self.next_identity) {
                self.next_identity = identity;
                self.matched = .{};
            }
            const gain = volume[0];
            if (mix < 0) {
                output.* = .{ outgoing[0] * gain, outgoing[1] * gain };
            } else if (b.external.len > style_port and i < b.external[style_port].len and
                MixStyle.read(@intFromFloat(b.external[style_port][i][0])) == .matched)
            {
                output.* = self.matched.apply(outgoing, incoming, mix, gain, b.format.sample_rate);
            } else if (mode[1] != 0) {
                output.* = dsp.autoMix(outgoing, incoming, mix, gain);
            } else output.* = .{
                dsp.crossfade(outgoing[0], incoming[0], mix) * gain,
                dsp.crossfade(outgoing[1], incoming[1], mix) * gain,
            };
            if (context) |present| present.dezip(output, b.format.sample_rate, identity);
        }
        if (routed) context.?.state.?.protect(b.outputs[0], routes[0..b.frames]);
    }
};

pub const SeparatedMixer = struct {
    matched: MatchedFade = .{},
    lead_eq: Equalizer = .{},
    next_eq: Equalizer = .{},
    settings: *const std.atomic.Value(u32),
    dry_frames: @import("../atomic.zig").U64 = .init(0),
    separation: [2]f32 = @splat(0),
    voice_target: ?*const std.atomic.Value(u32) = null,
    voice_gain: f32 = 1,
    peak_gain: f32 = 1,
    presentation: ?*const presentation_state.Context = null,
    next_identity: u32 = 0,

    const MixFrame = struct {
        lead: graph.Stereo = undefined,
        next: graph.Stereo = undefined,
        lead_weight: f32 = 1,
        next_weight: f32 = 0,
        gain: f32,
        progress: f32,
        matched: bool = false,
        split: bool = false,
    };

    fn finish(self: *SeparatedMixer, shape: MixFrame, rate: u32, peak_release: f32) graph.Stereo {
        if (shape.matched) return self.matched.apply(shape.lead, shape.next, shape.progress, shape.gain, rate);
        var mixed: graph.Stereo = undefined;
        for (&mixed, shape.lead, shape.next) |*sample, lead, next| {
            sample.* = (lead * shape.lead_weight + next * shape.next_weight) * shape.gain;
        }
        if (shape.split or self.peak_gain < 1) {
            // One linked gain, in the actual presented stereo domain.
            self.peak_gain = @min(1, self.peak_gain + peak_release);
            const peak = @max(@abs(mixed[0]), @abs(mixed[1]));
            if (peak > 0.995) self.peak_gain = @min(self.peak_gain, 0.995 / peak);
            for (&mixed) |*sample| sample.* *= self.peak_gain;
        }
        return mixed;
    }

    pub fn process(self: *SeparatedMixer, b: graph.Block) void {
        const settings = self.settings.load(.acquire);
        self.lead_eq.configure(settings, b.format.sample_rate);
        self.next_eq.configure(settings, b.format.sample_rate);
        if (b.discontinuity) {
            self.lead_eq.reset();
            self.next_eq.reset();
            self.separation = @splat(0);
            self.peak_gain = 1;
            self.matched = .{};
            self.next_identity = 0;
        }
        const fade_step = 1 / (@as(f32, @floatFromInt(b.format.sample_rate)) * 0.025);
        const peak_release = 1 / (@as(f32, @floatFromInt(b.format.sample_rate)) * 0.018);
        const target: f32 = if (self.voice_target) |level| @bitCast(level.load(.acquire)) else 1;
        var dry_frames: u64 = 0;
        const context = if (b.inputs.len == 16) self.presentation else null;
        const routed = if (context) |present| present.state != null else false;
        var routes: [graph.block_frames]graph.Stereo = undefined;
        var blocks: [graph.block_frames]MixFrame = undefined;
        // Keep neutral separation/WSOLA unchanged. Only the finished lane
        // waveforms (not the model inputs) enter headphone presentation.
        for (0..b.frames) |i| {
            const tags = if (b.inputs.len == 16) b.inputs[15][i] else graph.Stereo{ 0, 0 };
            const cancelled = if (context) |present| !present.accepts(tags[1]) else false;
            const progress = if (cancelled) -1 else b.inputs[12][i][0];
            const mode = if (cancelled) 0 else b.inputs[13][i][1];
            routes[i] = .{ tags[0], if (cancelled) 0 else tags[1] };
            const identity = presentation_state.laneIdentity(routes[i][1]);
            if (identity != self.next_identity) {
                self.next_identity = identity;
                self.next_eq.reset();
                self.separation[1] = 0;
                // The matched envelope carries paired correlation history.
                self.matched = .{};
            }
            const gain = b.external[volume_port][i][0];
            const authored = [2]bool{ routes[i][0] < 0, routes[i][1] < 0 };
            const lead_ready = b.inputs[5][i][0] > 0.9;
            const next_ready = b.inputs[11][i][0] > 0.9;
            const eligible = [_]bool{
                !authored[0] and lead_ready and (authored[1] or next_ready),
                !authored[1] and next_ready and (authored[0] or lead_ready),
            };
            for (&self.separation, eligible) |*level, valid| {
                const target_wet: f32 = if (mode > 1.5 and valid) 1 else 0;
                level.* += std.math.clamp(target_wet - level.*, -fade_step, fade_step);
            }
            if (b.inputs[13][i][0] != 0) {
                self.lead_eq.reset();
                self.next_eq.reset();
            }
            self.voice_gain += std.math.clamp(target - self.voice_gain, -fade_step, fade_step);
            // Lane 0 is the isolated vocal. Adjust the time-aligned dry signal
            // by its delta to preserve the original mix exactly at unity.
            var a = b.inputs[4][i];
            var next = if (cancelled) graph.Stereo{ 0, 0 } else b.inputs[10][i];
            if (self.voice_gain != 1) {
                for (0..2) |side| {
                    if (!authored[0]) a[side] += b.inputs[0][i][side] * (self.voice_gain - 1);
                    if (!cancelled and !authored[1]) next[side] += b.inputs[6][i][side] * (self.voice_gain - 1);
                }
            }
            const split = mode > 1.5 and progress > 0 and progress < 1;
            if (split and ((!authored[0] and !eligible[0]) or (!authored[1] and !eligible[1]))) dry_frames += 1;
            const style = MixStyle.read(@intFromFloat(b.inputs[14][i][0]));
            if (style == .matched and progress >= 0) {
                if (settings != 0) {
                    for (0..2) |side| {
                        a[side] = self.lead_eq.apply(a[side], side);
                        next[side] = self.next_eq.apply(next[side], side);
                    }
                }
                const shape: MixFrame = .{ .lead = a, .next = next, .gain = gain, .progress = progress, .matched = true };
                if (routed) blocks[i] = shape else {
                    b.outputs[0][i] = self.finish(shape, b.format.sample_rate, peak_release);
                    if (context) |present| present.dezip(&b.outputs[0][i], b.format.sample_rate, identity);
                }
                continue;
            }
            const vocal_handoff = b.inputs[14][i][1] < 0;
            const weights = if (split) style.weights(progress, b.inputs[12][i][1], std.math.clamp(mode - 2, 0, 1), vocal_handoff) else undefined;
            var shape: MixFrame = .{ .gain = gain, .progress = progress, .split = split };
            for (0..2) |side| {
                var lead = a[side];
                var following = next[side];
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
                        if (!authored[0]) lead += (separated_lead * reserve - lead) * self.separation[0];
                        if (!authored[1]) following += (separated_next * reserve - following) * self.separation[1];
                        shape.next_weight = 1;
                    } else if (mode != 0) {
                        shape.next_weight = dsp.smoothProgress(mix);
                        shape.lead_weight = 1 - shape.next_weight;
                    } else {
                        shape.lead_weight = @sqrt(1 - mix);
                        shape.next_weight = @sqrt(mix);
                    }
                }
                if (settings != 0) {
                    lead = self.lead_eq.apply(lead, side);
                    following = self.next_eq.apply(following, side);
                }
                shape.lead[side] = lead;
                shape.next[side] = following;
            }
            if (routed) blocks[i] = shape else {
                b.outputs[0][i] = self.finish(shape, b.format.sample_rate, peak_release);
                if (context) |present| present.dezip(&b.outputs[0][i], b.format.sample_rate, identity);
            }
        }
        if (routed) {
            var lead: [graph.block_frames]graph.Stereo = undefined;
            var next: [graph.block_frames]graph.Stereo = undefined;
            var lead_wet: [graph.block_frames]graph.Stereo = undefined;
            var next_wet: [graph.block_frames]graph.Stereo = undefined;
            for (blocks[0..b.frames], 0..) |shape, i| {
                lead[i] = shape.lead;
                next[i] = shape.next;
            }
            context.?.render(b, routes[0..b.frames], lead[0..b.frames], next[0..b.frames], lead_wet[0..b.frames], next_wet[0..b.frames]);
            for (blocks[0..b.frames], 0..) |*shape, i| {
                shape.lead = lead_wet[i];
                shape.next = next_wet[i];
                b.outputs[0][i] = self.finish(shape.*, b.format.sample_rate, peak_release);
                context.?.dezip(&b.outputs[0][i], b.format.sample_rate, presentation_state.laneIdentity(routes[i][1]));
            }
            context.?.state.?.protect(b.outputs[0], routes[0..b.frames]);
        }
        if (dry_frames != 0) _ = self.dry_frames.fetchAdd(dry_frames, .monotonic);
    }
};
