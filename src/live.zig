//! Start of the library that bash loads. The code is in src/live/.
//! It sits here because it also uses files of this folder.

const bash = @import("live/bash.zig");

pub const panic = bash.panic;

comptime {
    _ = bash;
}
