const std = @import("std");
const c = @import("c.zig").api;
const control = @import("engine_control.zig");

pub const Source = extern struct {
    context: ?*anyopaque,
    read_at: ?*const fn (?*anyopaque, i64, [*]u8, c_int) callconv(.c) c_int,
    get_size: ?*const fn (?*anyopaque) callconv(.c) i64,
    cancel: ?*const fn (?*anyopaque) callconv(.c) void,
    close: ?*const fn (?*anyopaque) callconv(.c) void,

    pub fn valid(self: Source) bool {
        return self.read_at != null and self.get_size != null and self.cancel != null and self.close != null;
    }
};

pub const Input = struct {
    source: Source,
    position: i64 = 0,

    pub fn read(context: ?*anyopaque, bytes: [*c]u8, count: c_int) callconv(.c) c_int {
        const self: *Input = @ptrCast(@alignCast(context.?));
        control.enterCallback();
        defer control.leaveCallback();
        const n = self.source.read_at.?(self.source.context, self.position, bytes, count);
        if (n == 0) return c.AVERROR_EOF;
        if (n < 0 or n > count) return -c.EIO;
        self.position = std.math.add(i64, self.position, n) catch return -c.EIO;
        return n;
    }

    pub fn seek(context: ?*anyopaque, offset: i64, whence: c_int) callconv(.c) i64 {
        const self: *Input = @ptrCast(@alignCast(context.?));
        control.enterCallback();
        defer control.leaveCallback();
        const mode = whence & ~@as(c_int, c.AVSEEK_FORCE);
        const base: i64 = switch (mode) {
            c.AVSEEK_SIZE => return self.source.get_size.?(self.source.context),
            c.SEEK_SET => 0,
            c.SEEK_CUR => self.position,
            c.SEEK_END => self.source.get_size.?(self.source.context),
            else => return -1,
        };
        if (base < 0) return -1;
        const next = std.math.add(i64, base, offset) catch return -1;
        if (next < 0) return -1;
        self.position = next;
        return next;
    }
};
