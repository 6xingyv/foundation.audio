test {
    _ = @import("queue.zig");
    _ = @import("ring.zig");
    _ = @import("nodes/dsp.zig");
    _ = @import("loudness.zig");
}
test {
    _ = @import("transport.zig");
}
test {
    _ = @import("handles.zig");
}
test {
    _ = @import("assets.zig");
}
test {
    _ = @import("protocol.zig");
}

test { _ = @import("nodes/spectrum.zig"); }
test { _ = @import("graph/graph_test.zig"); }
test { _ = @import("nodes/stem_lane.zig"); }
