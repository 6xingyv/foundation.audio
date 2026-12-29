const formats = @import("format.zig");
const Stereo = formats.Stereo;
const Format = formats.Format;
const Layout = formats.Layout;
const ports = @import("port.zig");
const Port = ports.Port;
const spatial = @import("../spatial/input.zig");

pub const Block = struct {
    format: Format,
    first_frame: u64,
    frames: usize,
    inputs: []const []const Stereo,
    outputs: []const []Stereo,
    external: []const []const Stereo,
    discontinuity: bool = false,
};

pub const PcmBlock = struct {
    sample_rate: u32,
    first_frame: u64,
    frames: usize,
    inputs: []const []const f32,
    outputs: []const []f32,
    input_layouts: []const Layout,
    output_layouts: []const Layout,
    discontinuity: bool = false,
};

pub const PcmProcess = *const fn (*anyopaque, PcmBlock) void;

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
    vtable: ?*const VTable = null,
    pcm_process: ?PcmProcess = null,
    inputs: []const Port = &.{},
    outputs: usize = 1,
    latency: usize = 0,
    bypass: bool = false,
    sample_rate: u32 = 0,
    quantum: usize = 0,
    input_layouts: []const Layout = &.{},
    output_layouts: []const Layout = &.{},
    input_mix: []const ports.Mix = &.{},
    input_signals: []const ports.Signal = &.{},
    output_signals: []const ports.Signal = &.{},
    external_port: ?usize = null,
    spatial_input: ?spatial.Adapter = null,

    pub fn bind(context: anytype, inputs: []const Port, outputs: usize) Node {
        const T = @typeInfo(@TypeOf(context)).pointer.child;
        return .{
            .context = context,
            .vtable = VTable.of(T),
            .inputs = inputs,
            .outputs = outputs,
            .external_port = if (T == External) context.port else null,
        };
    }

    pub fn bindSpeakerInput(adapter: *spatial.SpeakerInput, external_port: usize) Node {
        return bindSpatialInput(adapter, .{ .speakers = adapter }, external_port);
    }

    pub fn bindBinauralInput(adapter: *spatial.BinauralInput, external_port: usize) Node {
        return bindSpatialInput(adapter, .{ .binaural = adapter }, external_port);
    }

    pub fn bindAmbisonicInput(adapter: *spatial.AmbisonicInput, external_port: usize) Node {
        return bindSpatialInput(adapter, .{ .ambisonics = adapter }, external_port);
    }

    pub fn bindAmbisonicBinauralInput(adapter: *spatial.AmbisonicBinauralInput, external_port: usize) Node {
        return bindSpatialInput(adapter, .{ .ambisonic_binaural = adapter }, external_port);
    }

    fn bindSpatialInput(context: *anyopaque, adapter: spatial.Adapter, external_port: usize) Node {
        return .{
            .context = context,
            .external_port = external_port,
            .spatial_input = adapter,
            .output_layouts = @as(*const [1]Layout, @ptrCast(adapter.outputLayout())),
        };
    }

    pub fn bindPcm(context: anytype, inputs: []const Port, outputs: usize) Node {
        const T = @typeInfo(@TypeOf(context)).pointer.child;
        return .{
            .context = context,
            .pcm_process = &struct {
                fn process(raw: *anyopaque, block: PcmBlock) void {
                    const node: *T = @ptrCast(@alignCast(raw));
                    node.process(block);
                }
            }.process,
            .inputs = inputs,
            .outputs = outputs,
        };
    }
};

pub const External = struct {
    port: usize,

    pub fn process(self: *External, b: Block) void {
        @memcpy(b.outputs[0], b.external[self.port][0..b.frames]);
    }
};
