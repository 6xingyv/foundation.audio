pub fn framesUp(frames: usize, from: u32, to: u32) usize {
    return @intCast((@as(u64, frames) * to + from - 1) / from);
}
