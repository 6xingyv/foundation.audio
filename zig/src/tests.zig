test {
    _ = @import("queue.zig");
    _ = @import("ring.zig");
    _ = @import("nodes/dsp.zig");
    _ = @import("loudness.zig");
}
test {
    _ = @import("handles.zig");
}

test { _ = @import("nodes/spectrum.zig"); }
test { _ = @import("graph/graph_test.zig"); }
test { _ = @import("nodes/stem_lane.zig"); }

test { _ = @import("spatial/vbap.zig"); }

test { _ = @import("wake.zig"); }
test { _ = @import("spatial/head_pose.zig"); }
test { _ = @import("spatial/hrtf.zig"); }
test { _ = @import("spatial/peak_guard.zig"); }

test { _ = @import("spatial/binaural.zig"); }
test {
    _ = @import("spatial/early_reflections.zig");
    _ = @import("spatial/object_room.zig");
    _ = @import("spatial/reflection_renderer.zig");
}
test { _ = @import("spatial/ambisonics.zig"); }

test { _ = @import("graph/async.zig"); }

test { _ = @import("decode/block.zig"); }

test { _ = @import("output/sink.zig"); }
test { _ = @import("output/wire.zig"); }

test {
    _ = @import("decode/eac3_joc/basis.zig");
    _ = @import("decode/eac3_joc/oamd.zig");
    _ = @import("decode/eac3_joc/tables.zig");
}

test { _ = @import("spatial/track_graph.zig"); }

test {
    _ = @import("decode/truehd/access_unit.zig");
    _ = @import("decode/truehd/oamd.zig");
    _ = @import("decode/truehd/restart.zig");
    _ = @import("decode/truehd/backend.zig");
}

test { _ = @import("spatial/presentation.zig"); }

test { _ = @import("spatial/post_rate.zig"); }

test { _ = @import("spatial/scene_session.zig"); }
