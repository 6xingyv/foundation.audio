const std = @import("std");
pub const Mode = enum(u8) { once, list_loop, single_loop, shuffle };
pub const Item = union(enum) { path: [:0]const u8, fd: c_int };
pub const Entry = struct { item: Item, gain_db: ?f32 = null, gain_override: bool = false, transition_id: u64 = 0 };

/// Queue owns path strings. Descriptor ownership belongs to the engine.
pub const Queue = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    selected: ?usize = null,
    order: std.ArrayList(usize) = .empty,
    cursor: usize = 0,
    random: std.Random.DefaultPrng,

    pub fn init(allocator: std.mem.Allocator) Queue {
        var seed: u64 = undefined;
        std.Io.Threaded.global_single_threaded.io().random(std.mem.asBytes(&seed));
        return .{ .allocator = allocator, .random = .init(seed) };
    }
    pub fn deinit(self: *Queue) void {
        for (self.entries.items) |entry| switch (entry.item) {
            .path => |path| self.allocator.free(path),
            .fd => {},
        };
        self.entries.deinit(self.allocator);
        self.order.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn addPath(self: *Queue, path: []const u8) !void {
        return self.addPreparedPath(path, 0);
    }
    pub fn addPreparedPath(self: *Queue, path: []const u8, transition_id: u64) !void {
        const owned = try self.allocator.dupeSentinel(u8, path, 0);
        errdefer self.allocator.free(owned);
        try self.add(.{ .path = owned });
        self.entries.items[self.entries.items.len - 1].transition_id = transition_id;
    }
    pub fn add(self: *Queue, item: Item) !void {
        // Reserve before changing the entries/order or advancing the RNG.
        const size = try std.math.add(usize, self.entries.items.len, 1);
        try self.order.ensureTotalCapacity(self.allocator, size);
        try self.entries.append(self.allocator, .{ .item = item });
        self.order.clearRetainingCapacity();
    }
    pub fn select(self: *Queue, index: usize) bool {
        if (index >= self.entries.items.len) return false;
        self.selected = index;
        self.order.clearRetainingCapacity();
        return true;
    }
    pub fn move(self: *Queue, from: usize, to: usize) bool {
        if (from >= self.entries.items.len or to >= self.entries.items.len) return false;
        if (from == to) return true;
        const entry = self.entries.orderedRemove(from);
        self.entries.insertAssumeCapacity(to, entry);
        if (self.selected) |current| {
            self.selected = if (current == from) to else if (from < current and current <= to) current - 1 else if (to <= current and current < from) current + 1 else current;
        }
        self.order.clearRetainingCapacity();
        return true;
    }
    pub fn setGain(self: *Queue, index: usize, gain: f32) bool {
        if (index >= self.entries.items.len) return false;
        self.entries.items[index].gain_override = true;
        self.entries.items[index].gain_db = if (std.math.isFinite(gain)) std.math.clamp(gain, -60, 24) else null;
        return true;
    }
    fn drawFirst(self: *const Queue, prng: *std.Random.DefaultPrng) usize {
        const excluded = self.selected;
        const n = self.entries.items.len;
        if (n == 1) return 0;
        const pick = prng.random().uintLessThan(usize, n - @intFromBool(excluded != null));
        return if (excluded == null or pick < excluded.?) pick else pick + 1;
    }
    fn shuffle(self: *Queue) void {
        const n = self.entries.items.len;
        self.order.clearRetainingCapacity();
        self.cursor = 0;
        if (n == 0) return;
        const first = self.drawFirst(&self.random);
        if (self.selected) |index| self.order.appendAssumeCapacity(index);
        if (self.selected != first) self.order.appendAssumeCapacity(first);
        const fixed = self.order.items.len;
        for (0..n) |index| {
            if (index != first and self.selected != index) self.order.appendAssumeCapacity(index);
        }
        self.random.random().shuffle(usize, self.order.items[fixed..]);
    }
    pub fn peek(self: *const Queue, mode: Mode) !?usize {
        const n = self.entries.items.len;
        if (n == 0) return null;
        if (mode == .shuffle) {
            if (n == 1) return 0;
            if (self.order.items.len != n or self.cursor + 1 == n) {
                var copy = self.random;
                return self.drawFirst(&copy);
            }
            return self.order.items[if (self.selected == null) 0 else self.cursor + 1];
        }
        const current = self.selected orelse return 0;
        return switch (mode) {
            .once => if (current + 1 < n) current + 1 else null,
            .list_loop => (current + 1) % n,
            .single_loop => current,
            .shuffle => unreachable,
        };
    }
    pub fn next(self: *Queue, mode: Mode) !?usize {
        const index = (try self.peek(mode)) orelse return null;
        self.commit(index, mode);
        return index;
    }
    pub fn peekPrevious(self: *const Queue, mode: Mode) ?usize {
        const n = self.entries.items.len;
        if (n == 0) return null;
        const current = self.selected orelse return 0;
        return switch (mode) {
            .once => if (current > 0) current - 1 else null,
            .single_loop => current,
            .list_loop => (current + n - 1) % n,
            .shuffle => blk: {
                if (self.order.items.len == n)
                    break :blk self.order.items[(self.cursor + n - 1) % n];
                var copy = self.random;
                break :blk self.drawFirst(&copy);
            },
        };
    }
    pub fn previous(self: *Queue, mode: Mode) !?usize {
        const index = self.peekPrevious(mode) orelse return null;
        self.commitPrevious(index, mode);
        return index;
    }
    pub fn commit(self: *Queue, index: usize, mode: Mode) void {
        self.commitDirection(index, mode, false);
    }
    pub fn commitPrevious(self: *Queue, index: usize, mode: Mode) void {
        self.commitDirection(index, mode, true);
    }
    fn commitDirection(self: *Queue, index: usize, mode: Mode, previous_item: bool) void {
        if (mode == .shuffle) {
            if (self.order.items.len != self.entries.items.len or
                (!previous_item and index != self.selected and self.cursor + 1 == self.order.items.len and
                    (self.peek(.shuffle) catch unreachable) == index))
                self.shuffle();
            self.selected = index;
            for (self.order.items, 0..) |item, cursor| {
                if (item == index) {
                    self.cursor = cursor;
                    break;
                }
            }
        } else {
            self.selected = index;
            self.order.clearRetainingCapacity();
        }
    }
};

test "queue boundaries, move identity and shuffle peek stability" {
    var q = Queue.init(std.testing.allocator);
    defer q.deinit();
    for (0..4) |_| try q.addPath("track");
    try std.testing.expect(q.select(0));
    try std.testing.expectEqual(@as(?usize, null), try q.previous(.once));
    try std.testing.expectEqual(@as(?usize, 3), try q.previous(.list_loop));
    try std.testing.expect(q.setGain(3, -6));
    try std.testing.expect(q.move(3, 1));
    try std.testing.expectEqual(@as(?usize, 1), q.selected);
    try std.testing.expectEqual(@as(?f32, -6), q.entries.items[1].gain_db);
    for (0..20) |_| {
        const old = q.selected;
        const peek = try q.peek(.shuffle);
        try std.testing.expectEqual(old, q.selected);
        try std.testing.expectEqual(peek, try q.peek(.shuffle));
        try std.testing.expectEqual(peek, try q.next(.shuffle));
        try std.testing.expect(old != q.selected);
    }
}
