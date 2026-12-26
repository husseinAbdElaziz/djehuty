//! The few things that differ between macOS and Linux.

const builtin = @import("builtin");

pub const is_mac = builtin.os.tag == .macos;

/// The system name, for the prompts.
pub const name = if (is_mac) "macOS" else "Linux";
/// The family of ls, sed, find and grep that ships with the system.
pub const tools = if (is_mac) "BSD" else "GNU";
/// How messages call the machine.
pub const this_machine = if (is_mac) "this Mac" else "this computer";
/// The file in the home folder that bash reads when a terminal opens.
/// A terminal on a Mac starts a login shell, and that one does not read .bashrc.
pub const bash_rc = if (is_mac) ".bash_profile" else ".bashrc";
