const gains = @import("gain.zig");
const fades = @import("../transition/crossfade.zig");

pub const gain = gains.gain;
pub const Ramp = gains.Ramp;
pub const Silence = @import("silence.zig").Silence;
pub const crossfade = fades.crossfade;
pub const autoMix = fades.autoMix;
pub const smoothProgress = @import("../graph/automation.zig").smoothProgress;
