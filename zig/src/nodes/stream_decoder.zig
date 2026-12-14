const std = @import("std");
const decoder = @import("decoder.zig");
const c = decoder.c;
const Ring = @import("../ring.zig").Ring;
const Source = @import("../audio_source.zig").Source;
/// Progressive demux may block waiting for a complete packet. Isolate it from
/// engine commands so pause/settings/metadata/seek handover remain responsive.
pub const Worker = struct {
    allocator: std.mem.Allocator,
    source: ?decoder.Decoder = null,
    remote: ?Remote = null,
    rate: std.atomic.Value(u32) = .init(0),
    duration_ms: u64 = 0,
    track_gain_db: ?f32 = null,
    album_gain_db: ?f32 = null,
    track: @import("../transition/automix.zig").Track = .{},
    metadata: []u8 = &.{},
    pcm: Ring(f32),
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    const Remote = struct { source: Source, seekable: bool, rate: u32, seek_ms: u64 };
    pub fn create(allocator: std.mem.Allocator, source: decoder.Decoder) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .source = source, .pcm = try Ring(f32).init(allocator, 32768) };
        errdefer self.pcm.deinit(allocator);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    pub fn open(allocator: std.mem.Allocator, source: Source, seekable: bool, rate: u32, seek_ms: u64) !*Worker {
        return openBuffered(allocator, source, seekable, rate, seek_ms, 32768);
    }
    pub fn openBuffered(allocator: std.mem.Allocator, source: Source, seekable: bool, rate: u32, seek_ms: u64, capacity: usize) !*Worker {
        const self = try allocator.create(Worker);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .remote = .{ .source = source, .seekable = seekable, .rate = rate, .seek_ms = seek_ms },
            .pcm = try Ring(f32).init(allocator, capacity),
        };
        errdefer self.pcm.deinit(allocator);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    pub fn deinit(self: *Worker) void {
        self.cancelled.store(true, .release);
        if (self.remote) |remote| remote.source.cancel.?(remote.source.context);
        self.thread.?.join();
        if (self.source) |*source| source.deinit();
        if (self.remote) |remote| remote.source.close.?(remote.source.context);
        self.allocator.free(self.metadata);
        self.pcm.deinit(self.allocator);
        self.allocator.destroy(self);
    }
    fn run(self: *Worker) void {
        defer self.done.store(true, .release);
        self.decode() catch self.failed.store(true, .release);
    }
    fn isCancelled(self: *Worker) bool {
        return self.cancelled.load(.acquire) or (if (self.source) |source| if (source.input) |input| input.cancelled() else false else false);
    }
    fn decode(self: *Worker) !void {
        if (self.remote) |remote| {
            const seekable = remote.seekable and remote.source.get_size.?(remote.source.context) >= 0;
            self.source = try decoder.Decoder.openSource(self.allocator, remote.source, seekable, remote.rate);
            if (remote.seek_ms > 0) {
                if (seekable) try self.source.?.seek(remote.seek_ms) else {
                    self.source.?.skip_frames = remote.seek_ms * self.source.?.rate / 1000;
                }
            }
            const source = &self.source.?;
            self.duration_ms = source.duration_ms;
            self.track_gain_db = source.replayGain("replaygain_track_gain");
            self.album_gain_db = source.replayGain("replaygain_album_gain");
            self.track = @import("../transition/automix.zig").Track.read(source);
            self.metadata = @import("../metadata.zig").wire(self.allocator, source) catch &.{};
            self.rate.store(source.rate, .release);
        }
        while (!self.isCancelled()) {
            const samples = try self.source.?.read();
            if (samples.len == 0) return;
            var offset: usize = 0;
            while (offset < samples.len and !self.isCancelled()) {
                offset += self.pcm.push(samples[offset..]);
                if (offset < samples.len) c.fa_sleep_ms(1);
            }
        }
    }
};
