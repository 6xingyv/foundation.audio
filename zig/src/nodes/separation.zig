const std = @import("std");

const asynchronous = @import("../graph/async.zig");
const graph = @import("../graph/graph.zig");
const Stereo = graph.Stereo;

const fft = @import("fft.zig");
const Complex = fft.Complex;

pub const sample_rate = 48_000;
pub const fft_size = fft.fft_size;
pub const hop = 512;
pub const windows = 8;
pub const input_size = windows * 4 * (fft_size / 2);
pub const output_size = input_size * asynchronous.stems;
pub const frames = windows * hop;
pub const lookbehind = fft_size - hop;
pub const Stem = enum(usize) { vocals, drums, bass, other };

pub const Model = extern struct {
    context: ?*anyopaque,
    infer: ?*const fn (?*anyopaque, *const [input_size]f32, *[output_size]f32, bool) callconv(.c) bool,
    close: ?*const fn (?*anyopaque) callconv(.c) void,
};

pub const Separator = struct {
    a: std.mem.Allocator,
    model: Model,
    vocal_only: bool = false,
    window: [fft_size]f32,
    scratch: [fft_size]Complex = undefined,
    history: [fft_size]Stereo = @splat(.{ 0, 0 }),
    accumulation: [asynchronous.stems][fft_size]Stereo = @splat(@splat(.{ 0, 0 })),
    norm: [fft_size]f32 = @splat(0),
    features: [input_size]f32 = undefined,
    predictions: [output_size]f32 = undefined,

    pub fn create(a: std.mem.Allocator, model: Model) !*Separator {
        if (model.infer == null or model.close == null) return error.InvalidInference;
        const self = try a.create(Separator);
        self.* = .{ .a = a, .model = model, .window = undefined };
        const lap: f32 = 2 * std.math.pi / @as(f32, fft_size);
        for (&self.window, 0..) |*window, i| {
            window.* = 0.5 - 0.5 * @cos(lap * @as(f32, @floatFromInt(i)));
        }
        return self;
    }

    pub fn kernel(self: *Separator) asynchronous.Kernel {
        return .{
            .context = self,
            .process = process,
            .close = close,
            .chunk_frames = frames,
            .lookbehind_frames = lookbehind,
        };
    }

    fn close(context: *anyopaque) void {
        const self: *Separator = @ptrCast(@alignCast(context));
        self.model.close.?(self.model.context);
        self.a.destroy(self);
    }

    fn process(context: *anyopaque, input: []const Stereo, output: []asynchronous.StemFrame, reset: bool) bool {
        const self: *Separator = @ptrCast(@alignCast(context));
        if (reset) {
            self.history = @splat(.{ 0, 0 });
            self.accumulation = @splat(@splat(.{ 0, 0 }));
            self.norm = @splat(0);
        }
        for (0..windows) |window| {
            std.mem.copyForwards(Stereo, self.history[0..lookbehind], self.history[hop..]);
            @memcpy(self.history[lookbehind..], input[window * hop ..][0..hop]);
            for (0..2) |channel| {
                for (&self.scratch, &self.history, &self.window) |*bin, pcm, w| bin.* = .init(pcm[channel] * w, 0);
                fft.transform(&self.scratch, false);
                const offset = (window * 4 + 2 * channel) * (fft_size / 2);
                for (self.scratch[0 .. fft_size / 2], 0..) |bin, i| {
                    self.features[offset + i] = bin.re;
                    self.features[offset + fft_size / 2 + i] = bin.im;
                }
            }
        }
        if (!self.model.infer.?(self.model.context, &self.features, &self.predictions, reset)) return false;
        for (0..windows) |window| {
            for (&self.norm, &self.window) |*norm, w| norm.* += w * w;
            for (&self.accumulation, 0..) |*out, stem| {
                if (self.vocal_only and stem != 0) break;
                for (0..2) |channel| {
                    const offset = (window * 4 * asynchronous.stems + 4 * stem + 2 * channel) * (fft_size / 2);
                    self.scratch[0] = .init(self.predictions[offset], 0);
                    self.scratch[fft_size / 2] = .init(0, 0);
                    for (1..fft_size / 2) |i| {
                        const re = self.predictions[offset + i];
                        const im = self.predictions[offset + fft_size / 2 + i];
                        self.scratch[i] = .init(re, im);
                        self.scratch[fft_size - i] = .init(re, -im);
                    }
                    fft.transform(&self.scratch, true);
                    for (out, &self.scratch, &self.window) |*sample, time, w| {
                        sample[channel] += time.re * w / fft_size;
                    }
                }
                for (out[0..hop], self.norm[0..hop], output[window * hop ..][0..hop]) |pcm, norm, *sample| {
                    const scale = 1 / @max(norm, 1e-8);
                    sample[stem] = .{ pcm[0] * scale, pcm[1] * scale };
                }
                std.mem.copyForwards(Stereo, out[0..lookbehind], out[hop..]);
                @memset(out[lookbehind..], .{ 0, 0 });
            }
            std.mem.copyForwards(f32, self.norm[0..lookbehind], self.norm[hop..]);
            @memset(self.norm[lookbehind..], 0);
        }
        return true;
    }
};
