const std = @import("std");
const U64 = @import("atomic.zig").U64;

// Same-thread source/model callbacks must never wait for the engine worker
// that may be joining that very callback. Asynchronous enqueue elsewhere is OK.
threadlocal var callback_depth: u32 = 0;
pub fn enterCallback() void { callback_depth += 1; }
pub fn leaveCallback() void { callback_depth -= 1; }
pub fn inCallback() bool { return callback_depth != 0; }

const Attachment = struct {
    vm: *anyopaque,
    detach: *const fn (*anyopaque) void,
};
threadlocal var native_worker = false;
threadlocal var attachment: ?Attachment = null;

pub fn enterWorker() void { native_worker = true; }
pub fn leaveWorker() void {
    if (attachment) |owned| owned.detach(owned.vm);
    attachment = null;
    native_worker = false;
}
pub fn keepAttachment(vm: *anyopaque, detach: *const fn (*anyopaque) void) bool {
    if (!native_worker or attachment != null) return false;
    attachment = .{ .vm = vm, .detach = detach };
    return true;
}

/// Admission is a separate lifetime lane, independent of the synchronous
/// request mailbox. The owner closes admissions and waits on non-RT control
/// before freeing the data that existing calls can still see.
pub const Admission = struct {
    const closed: u32 = 1 << 31;
    state: std.atomic.Value(u32) = .init(0),

    pub fn enter(self: *Admission) bool {
        var current = self.state.load(.acquire);
        for (0..8) |_| {
            if (current >= closed - 1) return false;
            current = self.state.cmpxchgWeak(current, current + 1, .acq_rel, .acquire) orelse return true;
        }
        return false;
    }
    pub fn leave(self: *Admission) void {
        _ = self.state.fetchSub(1, .release);
    }
    pub fn close(self: *Admission) bool {
        return self.state.fetchOr(closed, .acq_rel) & closed == 0;
    }
    pub fn isClosed(self: *const Admission) bool {
        return self.state.load(.acquire) & closed != 0;
    }
    pub fn hasBorrowers(self: *const Admission) bool {
        return self.state.load(.acquire) & ~closed != 0;
    }
};

/// Paused flag and pending monotonic deadline are one atomic decision. A fire
/// from an earlier deadline cannot overwrite a later user pause/cancel/play.
pub const Pause = struct {
    const bit: u64 = 1 << 63;
    state: U64 = .init(0),
    pub fn load(self: *const Pause, comptime order: std.builtin.AtomicOrder) bool {
        return (self.state.load(order) & bit) != 0;
    }
    pub fn store(self: *Pause, paused: bool, comptime order: std.builtin.AtomicOrder) void {
        self.state.store(if (paused) bit else 0, order);
    }
    pub fn cancel(self: *Pause) void {
        while (true) {
            const old = self.state.load(.acquire);
            if (old & ~bit == 0 or self.state.compareExchange(old, old & bit)) return;
        }
    }
    pub fn deadline(self: *const Pause) u64 {
        return self.state.load(.acquire) & ~bit;
    }
    pub fn schedule(self: *Pause, requested_deadline: u64) void {
        if (requested_deadline == 0 or requested_deadline >= bit) return;
        const old = self.state.load(.acquire);
        if (old & bit != 0) _ = self.state.compareExchange(old, bit | requested_deadline);
    }
    pub fn resolve(self: *Pause, now: u64) bool {
        const old = self.state.load(.acquire);
        const stored_deadline = old & ~bit;
        if (stored_deadline != 0 and now >= stored_deadline) _ = self.state.compareExchange(old, 0);
        return self.load(.acquire);
    }
};
