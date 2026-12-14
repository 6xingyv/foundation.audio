pub const Render = *const fn (?*anyopaque, [*c]f32, u32) callconv(.c) void;
pub const Device = struct {
    context: *anyopaque,
    sample_rate: u32,
    ops: *const Ops,

    pub const Ops = struct {
        start: *const fn (*anyopaque) bool,
        stop: *const fn (*anyopaque) void,
        close: *const fn (*anyopaque) void,
        presentation_delay_ns: *const fn (*anyopaque) i64,
    };
};

pub const Open = *const fn (Render, *anyopaque) anyerror!Device;
