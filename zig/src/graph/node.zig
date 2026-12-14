const formats = @import("format.zig");
const Stereo = formats.Stereo;
const Format = formats.Format;
const Layout = formats.Layout;
const Port = @import("port.zig").Port;

pub const Block = struct {
    format: Format,
    first_frame: u64,
    frames: usize,
    inputs: []const []const Stereo,
    outputs: []const []Stereo,
    external: []const []const Stereo,
    discontinuity: bool = false,
};

pub const VTable = struct {
    process: *const fn (*anyopaque, Block) void,

    pub fn of(comptime T: type) *const VTable {
        return &struct {
            const vtable: VTable = .{ .process = process };
            fn process(context: *anyopaque, block: Block) void {
                const node: *T = @ptrCast(@alignCast(context));
                node.process(block);
            }
        }.vtable;
    }
};

pub const Node = struct {
    context: *anyopaque,
    vtable: *const VTable,
    inputs: []const Port = &.{},
    outputs: usize = 1,
    latency: usize = 0,
    bypass: bool = false,
    sample_rate: u32 = 0,
    quantum: usize = 0,
    input_layouts: []const Layout = &.{},
    output_layouts: []const Layout = &.{},
    from_external_clock: bool = false,

    pub fn bind(context: anytype, inputs: []const Port, outputs: usize) Node {
        const T = @typeInfo(@TypeOf(context)).pointer.child;
        return .{
            .context = context,
            .vtable = VTable.of(T),
            .inputs = inputs,
            .outputs = outputs,
            .from_external_clock = T == External,
        };
    }
};

pub const External = struct {
    port: usize,

    pub fn process(self: *External, b: Block) void {
        @memcpy(b.outputs[0], b.external[self.port][0..b.frames]);
    }
};
