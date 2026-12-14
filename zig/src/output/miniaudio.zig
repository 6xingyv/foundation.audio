const c = @import("../c.zig").api;
const backend = @import("backend.zig");
const Render = backend.Render;
const Device = backend.Device;

pub fn openDefault(render: Render, context: *anyopaque) !Device {
    var rate: u32 = 0;
    const handle = c.fa_device_open(render, context, &rate) orelse return error.AudioDeviceUnavailable;
    errdefer c.fa_device_close(handle);
    if (rate == 0) return error.InvalidOutputFormat;
    return .{ .context = handle, .sample_rate = rate, .ops = &default_ops };
}

const default_ops: Device.Ops = .{
    .start = startDefault,
    .stop = stopDefault,
    .close = closeDefault,
    .presentation_delay_ns = delayDefault,
};

fn startDefault(context: *anyopaque) bool {
    return c.fa_device_start(context) == 0;
}
fn stopDefault(context: *anyopaque) void {
    c.fa_device_stop(context);
}
fn closeDefault(context: *anyopaque) void {
    c.fa_device_close(context);
}
fn delayDefault(context: *anyopaque) i64 {
    return c.fa_device_output_delay_ns(context);
}
