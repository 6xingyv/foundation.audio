pub const max_ports = 16;

pub const Port = struct { node: usize, index: usize = 0 };

/// Exact retains the source layout. Neutral explicitly permits a stereo fold.
/// Presentation follows the output policy and may include spatial effects.
pub const Mix = enum { exact, neutral, presentation };

/// Audio and packed controls can share storage but are never interchangeable.
pub const Signal = enum { pcm, control };
