//! The few things that differ between macOS, Linux and Windows.

const std = @import("std");
const builtin = @import("builtin");

pub const is_mac = builtin.os.tag == .macos;
pub const is_windows = builtin.os.tag == .windows;

/// The system name, for the prompts.
pub const name = if (is_mac) "macOS" else if (is_windows) "Windows" else "Linux";
/// Which kind of ls, sed, find and grep the system has.
pub const tools = if (is_mac) "BSD" else "GNU";
/// For messages.
pub const this_machine = if (is_mac) "this Mac" else "this computer";
/// On a Mac the terminal opens a login shell, and that doesn't read .bashrc.
pub const bash_rc = if (is_mac) ".bash_profile" else ".bashrc";

/// The byte that makes the next one plain text: "my\ file", or "my` file" in PowerShell.
pub const escape = if (is_windows) '`' else '\\';

// Inside djehuty a Windows path has "/" too, like "C:/Users/me".
// Only what you type and what we put on the line can have "\".

/// True for a full path. On Windows it has to start with a drive: a path to another
/// computer ("//server/x") would send your Windows login there, just by looking at it.
pub inline fn isFullPath(path: []const u8) bool {
    if (is_windows) return path.len > 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and path[2] == '/';
    return path.len > 0 and path[0] == '/';
}

pub inline fn isSlash(c: u8) bool {
    return c == '/' or (is_windows and c == '\\');
}

pub inline fn findSlash(text: []const u8, from: usize) ?usize {
    if (is_windows) return std.mem.indexOfAnyPos(u8, text, from, "/\\");
    return std.mem.indexOfScalarPos(u8, text, from, '/');
}

pub inline fn findLastSlash(text: []const u8) ?usize {
    if (is_windows) return std.mem.lastIndexOfAny(u8, text, "/\\");
    return std.mem.lastIndexOfScalar(u8, text, '/');
}

/// The slash to put after a folder. On Windows it's "\", unless you typed "/".
pub inline fn slashFor(typed: []const u8) u8 {
    if (is_windows and std.mem.indexOfScalar(u8, typed, '/') == null) return '\\';
    return '/';
}

/// Turns "\" into "/" on Windows. Changes `path` itself.
pub inline fn plainSlashes(path: []u8) []u8 {
    if (is_windows) std.mem.replaceScalar(u8, path, '\\', '/');
    return path;
}
