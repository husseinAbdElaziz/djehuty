//! The library bash loads. The code is in src/live/.
//! This file is here because it also uses files from src/.

const bash = @import("live/bash.zig");

pub const panic = bash.panic;

comptime {
    _ = bash;
}
