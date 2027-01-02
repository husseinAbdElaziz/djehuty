//! Grey text and the menu while you type, in bash.
//!
//! bash loads this with: enable -f live.so _dj_live
//! It runs inside the user's shell, so:
//!   - We only hook the function that reads a key. bash keeps its editor and key bindings.
//!   - We only take a key while a suggestion is on screen. bash gets all the others.
//!   - Never wait for the daemon, a key always goes first.
//!   - No allocation, no threads, no signal handlers.
//!   - A bug turns off the suggestions and the shell keeps running. See `onPanic`.
//!   - If bash is missing something we need, the load fails and only Alt-G works.

const std = @import("std");
const keys = @import("keys.zig");
const paint = @import("paint.zig");
const platform = @import("../platform.zig");
const sanitize = @import("../sanitize.zig");
const alias = @import("alias.zig");
const link = @import("link.zig");
const rl = @import("readline.zig");
const state_mod = @import("state.zig");
const sys = if (platform.is_mac) @import("sys_mac.zig") else @import("sys_linux.zig");

const Builtin = extern struct {
    name: [*:0]const u8,
    function: *const fn (?*rl.WordList) callconv(.c) c_int,
    flags: c_int,
    long_doc: [*]const ?[*:0]const u8,
    short_doc: [*:0]const u8,
    handle: ?*anyopaque = null,
};
const long_doc = [_]?[*:0]const u8{ "Used by djehuty. Not for people.", null };
/// bash looks for the name of the command plus "_struct".
export var _dj_live_struct: Builtin = .{ .name = "_dj_live", .function = &command, .flags = 1, .long_doc = &long_doc, .short_doc = "_dj_live" };

var s: state_mod.State = .{};
var theme: paint.Theme = .{};
var old_getc: ?rl.GetKey = null;
/// When false we do nothing, for example after a bug.
var on = false;
var my_pid: i32 = 0;
/// Our text is on screen, right after the cursor.
var on_screen = false;
/// There's something to draw. We give the daemon a moment first, so we only draw once.
var dirty = false;
var last_history: c_int = -1;
/// True when bash draws on a terminal.
var terminal = false;

var cwd_buf: [4096]u8 = undefined;
var cwd: []const u8 = "";
var flags_buf: [8]u8 = undefined;
var flags: []const u8 = "";

var draw_buf: [128 * 1024]u8 = undefined;
var text_buf: [8192]u8 = undefined;

/// Wait this long for the daemon before drawing without it.
const settle_ms = 8;
/// Wait this long for more bytes after Esc. An arrow key sends them all at once.
const escape_ms = 100;

/// bash calls this when it loads the file. 0 means: don't load.
export fn _dj_live_builtin_load(_: ?[*:0]const u8) callconv(.c) c_int {
    // Another tool replaced the editor, or the keys come from somewhere else.
    if (rl.rl_redisplay_function != &rl.rl_redisplay) return 0;
    const getc = rl.rl_getc_function orelse return 0;
    // Loaded a second time. With our own function as the old one, a key press would never end.
    if (getc == &getKey) return 1;
    old_getc = getc;
    my_pid = sys.getpid();
    rl.rl_getc_function = &getKey;
    return 1;
}

export fn _dj_live_builtin_unload(_: ?[*:0]const u8) callconv(.c) void {
    stop();
}

fn stop() void {
    on = false;
    link.disconnect();
    if (rl.rl_getc_function == &getKey) rl.rl_getc_function = old_getc;
}

/// For example an index that's too big, or a number that doesn't fit.
/// Do what Ctrl-C does: leave the line and show a new prompt. The shell keeps running.
pub const panic = std.debug.FullPanic(onPanic);

fn onPanic(message: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    stop();
    write("\x1b[?7h\x1b[?2026l\x1b[0m\r\n" ++ paint.wipe ++ "djehuty: a bug stopped the suggestions in this shell: ");
    write(message);
    write("\r\n");
    rl.rl_free_line_state();
    rl.rl_cleanup_after_signal();
    rl.throw_to_top_level();
}

/// Called by shell/djehuty.bash. Returns 0 when it worked.
fn command(list: ?*rl.WordList) callconv(.c) c_int {
    var args: [16][]const u8 = undefined;
    var n: usize = 0;
    var next = list;
    while (next) |item| : (next = item.next) {
        if (n == args.len) return 1;
        const word = item.word orelse return 1;
        args[n] = std.mem.span(word.word orelse return 1);
        n += 1;
    }
    if (n == 0) return 1;
    const what = args[0];
    const rest = args[1..n];
    if (std.mem.eql(u8, what, "setup") and rest.len == 10) return @intFromBool(!setup(rest));
    if (!on) return 1;
    if (std.mem.eql(u8, what, "prompt") and rest.len == 2) {
        if (newPrompt(rest[0], rest[1])) return 0;
        // The plugin doesn't call us again after this. Stop, or we go on with the old folder.
        stop();
        return 1;
    }
    if (std.mem.eql(u8, what, "record") and rest.len == 3) return @intFromBool(!record(rest[0], rest[1], rest[2]));
    return 1;
}

/// The socket, then the DJEHUTY_* settings.
fn setup(args: []const []const u8) bool {
    if (!link.setSocket(args[0])) return false;
    s.menu_on = std.mem.eql(u8, args[1], "1");
    theme = .{
        .rows = std.fmt.parseInt(u8, args[2], 10) catch 8,
        .ghost = .parse(args[3]),
        .bg = .parse(args[4]),
        .fg = .parse(args[5]),
        .dim = .parse(args[6]),
        .match = .parse(args[7]),
        .sel_bg = .parse(args[8]),
        .sel_fg = .parse(args[9]),
    };
    on = true;
    return true;
}

/// Called before each prompt. `letters` are the flags for the daemon, see `onSuggest`.
fn newPrompt(folder: []const u8, letters: []const u8) bool {
    if (folder.len > cwd_buf.len or letters.len > flags_buf.len) return false;
    @memcpy(cwd_buf[0..folder.len], folder);
    cwd = cwd_buf[0..folder.len];
    @memcpy(flags_buf[0..letters.len], letters);
    flags = flags_buf[0..letters.len];
    s.newPrompt();
    link.answered = false;
    dirty = false;
    on_screen = false;
    last_history = -1;
    // We can't check this at load, because the start file loads us with "2>/dev/null".
    terminal = sys.isTerminal(2);
    return true;
}

/// False when there's no daemon.
fn record(code: []const u8, folder: []const u8, line: []const u8) bool {
    var counts: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&counts);
    s.takeCounts(&w) catch return false;
    var len_buf: [20]u8 = undefined;
    const len = std.fmt.bufPrint(&len_buf, "{d}", .{std.unicode.utf8CountCodepoints(line) catch line.len}) catch return false;
    // Only when the daemon answered for this line. Same as in zsh.
    if (link.answered) _ = link.send("k", &.{ len, w.buffered() });
    return link.send("x", &.{ code, folder, line, pidText() });
}

var pid_buf: [12]u8 = undefined;
fn pidText() []const u8 {
    return std.fmt.bufPrint(&pid_buf, "{d}", .{my_pid}) catch "";
}

/// bash calls this when it wants the next key.
fn getKey(stream: ?*rl.File) callconv(.c) c_int {
    const read = old_getc.?;
    if (!on or sys.getpid() != my_pid) return read(stream);
    if (!atCommandLine()) return give(read(stream));
    look();

    while (true) {
        // Nothing to draw and no daemon to listen to, so let bash read the key.
        if (!dirty and !on_screen and link.conn < 0) return give(read(stream));
        switch (wait(rl.fileno(stream), true, if (dirty) settle_ms else null)) {
            .first => {
                const c = read(stream);
                if (!on_screen or !take(c, stream)) return give(c);
                // We changed the line, so redraw it and ask the daemon again.
                rl.rl_last_func = null;
                if (rl.rl_redisplay_function) |redisplay| redisplay();
                look();
            },
            .second => if (link.receive(&s)) {
                dirty = false;
                show();
            },
            .time => {
                dirty = false;
                show();
            },
            .signal => {
                // Ctrl-C, a new window size, a child that ended, ...
                // Do what bash does with a signal here. For Ctrl-C this doesn't return.
                hide();
                const signal = rl._rl_caught_signal;
                if (signal != 0) {
                    s.forget();
                    dirty = false;
                    rl._rl_signal_handler(signal);
                }
                if (rl.rl_signal_event_hook) |hook| _ = hook();
                if (!on or !atCommandLine()) return give(read(stream));
                look();
                if (!dirty) show();
            },
            .failed => return give(read(stream)),
        }
    }
}

/// Only true at the prompt. Not for `read -e`, that can be a password.
fn atCommandLine() bool {
    if (!terminal or rl.executing_builtin != 0 or rl._rl_echoing_p == 0) return false;
    if (rl.rl_readline_state & rl.reading_key == 0 or rl.rl_readline_state & rl.busy != 0) return false;
    const map = rl.rl_get_keymap() orelse return false;
    return map == @as([*]rl.KeymapEntry, &rl.emacs_standard_keymap) or map == @as([*]rl.KeymapEntry, &rl.vi_insertion_keymap);
}

/// Null when the cursor isn't at the end, or the line has a byte that the daemon drops.
/// Its positions would be wrong for our line then.
fn currentLine() ?[]const u8 {
    const text = rl.rl_line_buffer orelse return null;
    if (rl.rl_end < 0 or rl.rl_end > state_mod.max_line or rl.rl_point != rl.rl_end) return null;
    const line = text[0..@intCast(rl.rl_end)];
    return if (sanitize.isClean(line)) line else null;
}

/// Asks the daemon when the line changed.
fn look() void {
    const line = currentLine() orelse {
        s.forget();
        return;
    };
    const history = rl.where_history();
    const walked = last_history >= 0 and history != last_history;
    last_history = history;
    if (s.isFor(line)) {
        if (!on_screen and !s.empty()) dirty = true;
        return;
    }
    if (walked and line.len > 0) {
        // No menu for a line from the history.
        s.clear();
        s.typed(line);
        s.clear();
        return;
    }
    s.typed(line);
    const first = rl.current_command_line_count == 0;
    // Nothing to suggest on an empty second line.
    if (line.len == 0 and !first) return;
    ask(line, first);
    dirty = true;
}

/// Gives a key to bash. Our text goes away first, unless the key only adds or deletes a letter.
fn give(c: c_int) c_int {
    if (on_screen and !keepsText(c)) hide();
    if (c == '\r' or c == '\n') {
        // The line is done. Close the socket, so it's not open while the command runs.
        s.forget();
        dirty = false;
        link.disconnect();
    }
    return c;
}

fn boundTo(c: c_int, function: rl.Command) bool {
    const map = rl.rl_get_keymap() orelse return false;
    const entry = map[@intCast(c)];
    return entry.type == 0 and entry.function == function;
}

fn keepsText(c: c_int) bool {
    if (c < 0x20 or c > 0x7f) return c == 8 and boundTo(c, &rl.rl_rubout);
    return boundTo(c, &rl.rl_insert) or boundTo(c, &rl.rl_rubout);
}

/// True when the key was for us.
fn take(c: c_int, stream: ?*rl.File) bool {
    switch (c) {
        '\t' => {
            if (!s.tabPicks()) return pick(s.takeTab());
            s.down();
            show();
            return true;
        },
        // Enter only picks a row after the user moved to one. Otherwise it runs the line.
        '\r' => return s.sel > 0 and pick(s.takeRow()),
        0x05, 0x06 => return (boundTo(c, &rl.rl_end_of_line) or boundTo(c, &rl.rl_forward_char)) and change(s.takeGhost()),
        0x1b => return escape(stream),
        else => return false,
    }
}

fn pick(edit: ?state_mod.Edit) bool {
    if (!change(edit)) return false;
    s.clear();
    return true;
}

/// Esc, or a key that starts with it.
fn escape(stream: ?*rl.File) bool {
    var bytes: [keys.max_len]u8 = undefined;
    var n: usize = 0;
    const key: ?keys.Key = while (true) {
        switch (keys.find(bytes[0..n])) {
            .key => |k| break k,
            .other => break null,
            .more => {},
        }
        if (n == bytes.len or wait(rl.fileno(stream), false, escape_ms) != .first) break null;
        const c = old_getc.?(stream);
        if (c < 0) break null;
        bytes[n] = @intCast(c);
        n += 1;
    };
    if (key) |k| if (useKey(k)) return true;
    // Just Esc closes the menu. In vi mode Esc already has a job.
    if (n == 0 and s.n_rows > 0 and rl.rl_get_keymap() == @as([*]rl.KeymapEntry, &rl.emacs_standard_keymap)) {
        s.hidden = true;
        s.clearList();
        show();
        return true;
    }
    // Not for us, so bash reads these after the Esc.
    for (bytes[0..n]) |b| _ = rl.rl_stuff_char(b);
    return false;
}

fn useKey(key: keys.Key) bool {
    switch (key) {
        .down => {
            if (s.n_rows == 0) return false;
            s.down();
            show();
            return true;
        },
        .up => {
            if (!s.up()) return false;
            show();
            return true;
        },
        .right, .end => return change(s.takeGhost()),
        .word => return change(s.takeWord()),
    }
}

/// One undo takes all of it back.
fn change(edit: ?state_mod.Edit) bool {
    const e = edit orelse return false;
    const line = currentLine() orelse return false;
    if (e.drop > line.len or e.text.len + 2 > text_buf.len) return false;
    if (std.mem.indexOfScalar(u8, e.text, 0) != null) return false;
    @memcpy(text_buf[0..e.text.len], e.text);
    var len = e.text.len;
    if (e.space) {
        text_buf[len] = ' ';
        len += 1;
    }
    text_buf[len] = 0;
    hide();
    _ = rl.rl_begin_undo_group();
    if (e.drop > 0) {
        const from: c_int = @intCast(line.len - e.drop);
        _ = rl.rl_delete_text(from, rl.rl_end);
        rl.rl_point = from;
    }
    _ = rl.rl_insert_text(text_buf[0..len :0]);
    _ = rl.rl_end_undo_group();
    return true;
}

fn write(bytes: []const u8) void {
    sys.write(rl.fileno(rl.rl_outstream), bytes);
}

fn hide() void {
    if (!on_screen) return;
    on_screen = false;
    _ = rl.fflush(rl.rl_outstream);
    write(paint.wipe);
}

/// Only call this with the cursor at the end of the line.
fn show() void {
    if (currentLine() == null) return;
    if (s.empty()) return hide();
    var lines: c_int = 0;
    var cols: c_int = 0;
    rl.rl_get_screen_size(&lines, &cols);
    if (lines <= 0 or cols <= 0) return hide();
    var w: std.Io.Writer = .fixed(&draw_buf);
    paint.draw(&w, &s, &theme, .{
        .cols = @intCast(cols),
        .lines = @intCast(lines),
        .col = @intCast(@max(0, rl._rl_last_c_pos)),
        .used = @intCast(@max(0, rl._rl_vis_botlin) + 1),
    }) catch return hide();
    _ = rl.fflush(rl.rl_outstream);
    write(w.buffered());
    on_screen = true;
}

/// first: a key. second: the daemon.
pub const Woke = enum { first, second, time, signal, failed };

/// Waits for a key or the daemon. A key goes first.
fn wait(key_fd: c_int, with_daemon: bool, ms: ?u32) Woke {
    return sys.wait(key_fd, if (with_daemon) link.conn else -1, ms, &rl._rl_caught_signal);
}

fn ask(line: []const u8, first: bool) void {
    var seq_buf: [20]u8 = undefined;
    const seq = std.fmt.bufPrint(&seq_buf, "{d}", .{s.seq}) catch return;
    var full_buf: [2 * state_mod.max_line]u8 = undefined;
    const full = alias.expand(&full_buf, line);
    var letters_buf: [flags_buf.len + 4]u8 = undefined;
    // "p": one field per row. "s": this is bash. "n": not the first line of the command.
    const letters = std.fmt.bufPrint(&letters_buf, "pts{s}{s}", .{ flags, if (first) "" else "n" }) catch return;
    _ = link.send("s", &.{ seq, cwd, line, full, pidText(), letters });
}
