pub const Stereo = [2]f32;

pub const Format = struct {
    sample_rate: u32,
    layout: Layout = .stereo,
};
pub const Layout = enum { mono, stereo };
