//! What we use from bash and its editor, readline.

const std = @import("std");
const platform = @import("../platform.zig");

pub const File = opaque {};
pub const GetKey = *const fn (?*File) callconv(.c) c_int;
pub const Command = *const fn (c_int, c_int) callconv(.c) c_int;
pub const KeymapEntry = extern struct { type: u8, function: ?Command };
pub const Alias = extern struct { name: ?[*:0]u8, value: ?[*:0]u8, flags: u8 };
pub const Word = extern struct { word: ?[*:0]u8, flags: c_int };
pub const WordList = extern struct { next: ?*WordList, word: ?*Word };

pub extern var rl_line_buffer: ?[*]u8;
pub extern var rl_point: c_int;
pub extern var rl_end: c_int;
pub extern var rl_outstream: ?*File;
pub extern var rl_readline_state: c_ulong;
pub extern var rl_getc_function: ?GetKey;
pub extern var rl_redisplay_function: ?*const fn () callconv(.c) void;
pub extern var rl_signal_event_hook: ?*const fn () callconv(.c) c_int;
pub extern var rl_last_func: ?Command;
pub extern var _rl_last_c_pos: c_int;
pub extern var _rl_vis_botlin: c_int;
pub extern var _rl_caught_signal: c_int;
pub extern var _rl_echoing_p: c_int;
pub extern var executing_builtin: c_int;
pub extern var current_command_line_count: c_int;
pub extern var emacs_standard_keymap: [257]KeymapEntry;
pub extern var vi_insertion_keymap: [257]KeymapEntry;

// These must be "pub", see `needed`.
pub extern fn rl_redisplay() callconv(.c) void;
pub extern fn rl_insert(c_int, c_int) callconv(.c) c_int;
pub extern fn rl_rubout(c_int, c_int) callconv(.c) c_int;
pub extern fn rl_forward_char(c_int, c_int) callconv(.c) c_int;
pub extern fn rl_end_of_line(c_int, c_int) callconv(.c) c_int;
pub extern fn rl_get_keymap() callconv(.c) ?[*]KeymapEntry;
pub extern fn rl_insert_text([*:0]const u8) callconv(.c) c_int;
pub extern fn rl_delete_text(c_int, c_int) callconv(.c) c_int;
pub extern fn rl_begin_undo_group() callconv(.c) c_int;
pub extern fn rl_end_undo_group() callconv(.c) c_int;
pub extern fn rl_stuff_char(c_int) callconv(.c) c_int;
pub extern fn rl_get_screen_size(*c_int, *c_int) callconv(.c) void;
pub extern fn _rl_signal_handler(c_int) callconv(.c) void;
pub extern fn rl_free_line_state() callconv(.c) void;
pub extern fn rl_cleanup_after_signal() callconv(.c) void;
pub extern fn where_history() callconv(.c) c_int;
pub extern fn find_alias([*:0]const u8) callconv(.c) ?*Alias;
pub extern fn throw_to_top_level() callconv(.c) noreturn;
pub extern fn fflush(?*File) callconv(.c) c_int;
pub extern fn fileno(?*File) callconv(.c) c_int;

/// macOS looks up a function when it's first called, and kills bash when it's missing.
/// With its address in here only the load fails.
const needed = blk: {
    var list: []const *const anyopaque = &.{};
    for (std.meta.declarations(@This())) |name| {
        const value = &@field(@This(), name);
        if (@typeInfo(@TypeOf(value.*)) == .@"fn") list = list ++ .{@as(*const anyopaque, @ptrCast(value))};
    }
    break :blk list[0..list.len].*;
};
comptime {
    if (platform.is_mac) @export(&needed, .{ .name = "_dj_live_needed" });
}

// Bits of rl_readline_state, from readline.h.
pub const reading_key = 0x8;
/// In a search, after a number argument, in a macro, in a completion ...
pub const busy = 0x80 | 0x100 | 0x200 | 0x400 | 0x800 | 0x1000 | 0x4000 | 0x10000 | 0x80000 | 0x100000 | 0x200000 | 0x800000;
