//! The few things that differ between macOS and Linux.

const builtin = @import("builtin");

pub const is_mac = builtin.os.tag == .macos;

/// The system name, for the prompts.
pub const name = if (is_mac) "macOS" else "Linux";
/// Which kind of ls, sed, find and grep the system has.
pub const tools = if (is_mac) "BSD" else "GNU";
/// For messages.
pub const this_machine = if (is_mac) "this Mac" else "this computer";
/// On a Mac the terminal opens a login shell, and that doesn't read .bashrc.
pub const bash_rc = if (is_mac) ".bash_profile" else ".bashrc";
