const std = @import("std");
const windows = std.os.windows;
const use_event = @import("builtin").os.tag == .windows;
const io = std.Io.Threaded.global_single_threaded.io();

/// Single waiter, any number of publishers. Take a ticket *before* checking
/// the work predicate. An event that races with parking then either changes
/// the ticket or wakes the futex; it cannot leave the waiter asleep.
pub const Wake = struct {
    epoch: std.atomic.Value(u32) = .init(0),
    parked: std.atomic.Value(bool) = .init(false),
    event: if (use_event) windows.HANDLE else void = undefined,

    pub fn init() !Wake {
        var self: Wake = .{};
        // Zig's Windows futex uses a userspace parking lock. Use a native
        // auto-reset event so an audio-side signal never takes that lock.
        if (use_event) {
            const synchronize_and_modify = @as(windows.ACCESS_MASK, @bitCast(@as(u32, 0x00100002)));
            if (windows.ntdll.NtCreateEvent(&self.event, synchronize_and_modify, null, .Synchronization, .FALSE) != .SUCCESS)
                return error.WakeEventUnavailable;
        }
        return self;
    }

    pub fn deinit(self: *Wake) void {
        if (use_event) _ = windows.ntdll.NtClose(self.event);
    }

    pub fn ticket(self: *const Wake) u32 {
        return self.epoch.load(.seq_cst);
    }

    /// May be called from a real-time producer: no wait, mutex, or allocation.
    /// Only the first publisher in a parked epoch enters the OS wake path.
    pub fn notify(self: *Wake) void {
        _ = self.epoch.fetchAdd(1, .seq_cst);
        if (self.parked.load(.seq_cst) and self.parked.swap(false, .seq_cst)) {
            if (use_event)
                _ = windows.ntdll.NtSetEvent(self.event, null)
            else
                std.Io.futexWake(io, u32, &self.epoch.raw, 1);
        }
    }

    /// Bounded control-only wait. Used only while replacing an already
    /// published transition; normal refill continues to park indefinitely.
    pub fn waitFor(self: *Wake, observed: u32, ns: u64) void {
        self.parked.store(true, .seq_cst);
        defer self.parked.store(false, .seq_cst);
        if (self.ticket() != observed) return;
        if (use_event) {
            const timeout: windows.LARGE_INTEGER = -@as(i64, @intCast(@max(1, ns / 100)));
            _ = windows.ntdll.NtWaitForSingleObject(self.event, .FALSE, &timeout);
        } else {
            std.Io.futexWaitTimeout(io, u32, &self.epoch.raw, observed, .{ .duration = .{
                .clock = .awake,
                .raw = .fromNanoseconds(ns),
            } }) catch {};
        }
    }

    pub fn wait(self: *Wake, observed: u32) void {
        self.parked.store(true, .seq_cst);
        defer self.parked.store(false, .seq_cst);
        if (self.ticket() == observed) {
            if (use_event)
                _ = windows.ntdll.NtWaitForSingleObject(self.event, .FALSE, null)
            else
                std.Io.futexWaitUncancelable(io, u32, &self.epoch.raw, observed);
        }
    }
};

test "wake remembers a notification before the waiter parks" {
    var wake = try Wake.init();
    defer wake.deinit();
    const before = wake.ticket();
    wake.notify();
    wake.wait(before);
    try std.testing.expect(!wake.parked.load(.acquire));
    try std.testing.expect(before != wake.ticket());
}

test "wake unblocks a parked waiter without timed polling" {
    var wake = try Wake.init();
    defer wake.deinit();
    const Runner = struct {
        fn run(w: *Wake) void {
            const before = w.ticket();
            while (w.ticket() == before) w.wait(before);
        }
    };
    const worker = try std.Thread.spawn(.{}, Runner.run, .{&wake});
    while (!wake.parked.load(.acquire)) std.atomic.spinLoopHint();
    wake.notify();
    worker.join();
    try std.testing.expect(!wake.parked.load(.acquire));
}
