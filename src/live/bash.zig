//! Grey text and the list while you type, in bash.
//!
//! bash loads this file into itself: enable -f live.so _dj_live
//! It is a small library, so all of this runs inside the user's shell. The rules:
//!   - One hook only: the function that reads a key. bash keeps its editor and its key bindings.
//!   - A key is ours only while a suggestion is on screen. Else bash gets it as it is.
//!   - Never wait for the daemon. A key always goes first.
//!   - No memory from the system, no thread, no signal handler.
//!   - A bug stops the suggestions, not the shell. See `onPanic`.
//!   - A name that bash does not have stops the load. Then shell/djehuty.bash uses Alt-G only.

const std = @import("std");
const linux = std.os.linux;
const keys = @import("keys.zig");
const paint = @import("paint.zig");
const state_mod = @import("state.zig");
const wire = @import("../wire.zig");

// ---------------------------------------------------------------- what bash and its line editor have

const File = opaque {};
const GetKey = *const fn (?*File) callconv(.c) c_int;
const Command = *const fn (c_int, c_int) callconv(.c) c_int;
const KeymapEntry = extern struct { type: u8, function: ?Command };
const Alias = extern struct { name: ?[*:0]u8, value: ?[*:0]u8, flags: u8 };
const Word = extern struct { word: ?[*:0]u8, flags: c_int };
const WordList = extern struct { next: ?*WordList, word: ?*Word };

extern var rl_line_buffer: ?[*]u8;
extern var rl_point: c_int;
extern var rl_end: c_int;
extern var rl_outstream: ?*File;
extern var rl_readline_state: c_ulong;
extern var rl_getc_function: ?GetKey;
extern var rl_redisplay_function: ?*const fn () callconv(.c) void;
extern var rl_signal_event_hook: ?*const fn () callconv(.c) c_int;
extern var rl_last_func: ?Command;
extern var _rl_last_c_pos: c_int;
extern var _rl_vis_botlin: c_int;
extern var _rl_caught_signal: c_int;
extern var _rl_echoing_p: c_int;
extern var executing_builtin: c_int;
extern var current_command_line_count: c_int;
extern var emacs_standard_keymap: [257]KeymapEntry;
extern var vi_insertion_keymap: [257]KeymapEntry;

extern fn rl_redisplay() callconv(.c) void;
extern fn rl_insert(c_int, c_int) callconv(.c) c_int;
extern fn rl_rubout(c_int, c_int) callconv(.c) c_int;
extern fn rl_forward_char(c_int, c_int) callconv(.c) c_int;
extern fn rl_end_of_line(c_int, c_int) callconv(.c) c_int;
extern fn rl_get_keymap() callconv(.c) ?[*]KeymapEntry;
extern fn rl_insert_text([*:0]const u8) callconv(.c) c_int;
extern fn rl_delete_text(c_int, c_int) callconv(.c) c_int;
extern fn rl_begin_undo_group() callconv(.c) c_int;
extern fn rl_end_undo_group() callconv(.c) c_int;
extern fn rl_stuff_char(c_int) callconv(.c) c_int;
extern fn rl_get_screen_size(*c_int, *c_int) callconv(.c) void;
extern fn _rl_signal_handler(c_int) callconv(.c) void;
extern fn rl_free_line_state() callconv(.c) void;
extern fn rl_cleanup_after_signal() callconv(.c) void;
extern fn where_history() callconv(.c) c_int;
extern fn find_alias([*:0]const u8) callconv(.c) ?*Alias;
extern fn throw_to_top_level() callconv(.c) noreturn;
extern fn fflush(?*File) callconv(.c) c_int;
extern fn fileno(?*File) callconv(.c) c_int;

// From readline.h. Bits of rl_readline_state.
const reading_key = 0x8;
/// In a search, after a number argument, in a macro, in a completion ...
const busy = 0x80 | 0x100 | 0x200 | 0x400 | 0x800 | 0x1000 | 0x4000 | 0x10000 | 0x80000 | 0x100000 | 0x200000 | 0x800000;

const Builtin = extern struct {
    name: [*:0]const u8,
    function: *const fn (?*WordList) callconv(.c) c_int,
    flags: c_int,
    long_doc: [*]const ?[*:0]const u8,
    short_doc: [*:0]const u8,
    handle: ?*anyopaque = null,
};
const long_doc = [_]?[*:0]const u8{ "Used by djehuty. Not for people.", null };
/// bash looks for the name of the command plus "_struct".
export var _dj_live_struct: Builtin = .{ .name = "_dj_live", .function = &command, .flags = 1, .long_doc = &long_doc, .short_doc = "_dj_live" };

// ---------------------------------------------------------------- our side

var s: state_mod.State = .{};
var theme: paint.Theme = .{};
var old_getc: ?GetKey = null;
/// False: we do nothing at all. Also after a bug.
var on = false;
var my_pid: i32 = 0;
/// Our text is on screen, right after the cursor.
var on_screen = false;
/// There is something to draw. We give the daemon a moment first, so it is drawn once.
var dirty = false;
var last_history: c_int = -1;
/// bash draws on a terminal, and not into a file.
var terminal = false;
/// The daemon said something for this command line.
var answered = false;

var cwd_buf: [4096]u8 = undefined;
var cwd: []const u8 = "";
var flags_buf: [8]u8 = undefined;
var flags: []const u8 = "";
var socket_buf: [107]u8 = undefined;
var socket: []const u8 = "";

var conn: i32 = -1;
var in_buf: [2 * wire.max_line]u8 = undefined;
var in_len: usize = 0;
var out_buf: [wire.max_line]u8 = undefined;
var draw_buf: [128 * 1024]u8 = undefined;
var text_buf: [8192]u8 = undefined;

/// How long to wait for the daemon before the screen is drawn without it.
const settle_ms = 8;
/// After Esc: do more bytes come? An arrow key sends all of them at once.
const escape_ms = 100;

/// bash calls this when it loads the file. 0 means: do not load.
export fn _dj_live_builtin_load(_: ?[*:0]const u8) callconv(.c) c_int {
    // Another tool replaced the editor, or the keys come from somewhere else.
    if (rl_redisplay_function != &rl_redisplay) return 0;
    old_getc = rl_getc_function orelse return 0;
    my_pid = linux.getpid();
    rl_getc_function = &getKey;
    return 1;
}

export fn _dj_live_builtin_unload(_: ?[*:0]const u8) callconv(.c) void {
    stop();
}

fn stop() void {
    on = false;
    disconnect();
    if (rl_getc_function == &getKey) rl_getc_function = old_getc;
}

/// A bug: an index that is too big, a number that does not fit ...
/// Do what Ctrl-C does: leave the line and show a new prompt. The shell goes on without us.
pub const panic = std.debug.FullPanic(onPanic);

fn onPanic(message: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    stop();
    write("\x1b[?7h\x1b[?2026l\x1b[0m\r\n" ++ paint.wipe ++ "djehuty: a bug stopped the suggestions in this shell: ");
    write(message);
    write("\r\n");
    rl_free_line_state();
    rl_cleanup_after_signal();
    throw_to_top_level();
}

/// What shell/djehuty.bash calls. Returns 0 when it worked.
fn command(list: ?*WordList) callconv(.c) c_int {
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
    if (std.mem.eql(u8, what, "prompt") and rest.len == 2) return @intFromBool(!newPrompt(rest[0], rest[1]));
    if (std.mem.eql(u8, what, "record") and rest.len == 3) return @intFromBool(!record(rest[0], rest[1], rest[2]));
    return 1;
}

/// The socket, then the DJEHUTY_* settings.
fn setup(args: []const []const u8) bool {
    if (args[0].len == 0 or args[0].len > socket_buf.len) return false;
    @memcpy(socket_buf[0..args[0].len], args[0]);
    socket = socket_buf[0..args[0].len];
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

/// Before each prompt: the folder, and the letters for the daemon (see `onSuggest`).
fn newPrompt(folder: []const u8, letters: []const u8) bool {
    if (folder.len > cwd_buf.len or letters.len > flags_buf.len) return false;
    @memcpy(cwd_buf[0..folder.len], folder);
    cwd = cwd_buf[0..folder.len];
    @memcpy(flags_buf[0..letters.len], letters);
    flags = flags_buf[0..letters.len];
    s.newPrompt();
    answered = false;
    dirty = false;
    on_screen = false;
    last_history = -1;
    // Asked here and not at the start: the start file loads us with "2>/dev/null".
    var size: std.posix.winsize = undefined;
    terminal = linux.errno(linux.ioctl(2, linux.T.IOCGWINSZ, @intFromPtr(&size))) == .SUCCESS;
    return true;
}

/// A command ran. The daemon learns it. False: no daemon.
fn record(code: []const u8, folder: []const u8, line: []const u8) bool {
    var counts: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&counts);
    s.takeCounts(&w) catch return false;
    var len_buf: [20]u8 = undefined;
    const len = std.fmt.bufPrint(&len_buf, "{d}", .{std.unicode.utf8CountCodepoints(line) catch line.len}) catch return false;
    // Only when djehuty gave something for this line. Same as in zsh.
    if (answered) _ = send("k", &.{ len, w.buffered() });
    return send("x", &.{ code, folder, line, pidText() });
}

var pid_buf: [12]u8 = undefined;
fn pidText() []const u8 {
    return std.fmt.bufPrint(&pid_buf, "{d}", .{my_pid}) catch "";
}

// ---------------------------------------------------------------- the hook

/// bash wants the next key.
fn getKey(stream: ?*File) callconv(.c) c_int {
    const read = old_getc.?;
    if (!on or linux.getpid() != my_pid) return read(stream);
    if (!atCommandLine()) return give(read(stream));
    look();

    while (true) {
        // Nothing to draw and nobody to listen to: bash reads the key alone.
        if (!dirty and !on_screen and conn < 0) return give(read(stream));
        switch (wait(fileno(stream), true, if (dirty) settle_ms else null)) {
            .key => {
                const c = read(stream);
                if (!on_screen or !take(c, stream)) return give(c);
                // The line changed: show it, and ask for more.
                rl_last_func = null;
                if (rl_redisplay_function) |redisplay| redisplay();
                look();
            },
            .daemon => if (receive()) {
                dirty = false;
                show();
            },
            .time => {
                dirty = false;
                show();
            },
            .signal => {
                // Ctrl-C, a new window size, a child that ended ...
                // Do what bash does when a signal wakes it here. For Ctrl-C this does not come back.
                hide();
                const signal = _rl_caught_signal;
                if (signal != 0) {
                    s.forget();
                    dirty = false;
                    _rl_signal_handler(signal);
                }
                if (rl_signal_event_hook) |hook| _ = hook();
                if (!on or !atCommandLine()) return give(read(stream));
                look();
                if (!dirty) show();
            },
            .failed => return give(read(stream)),
        }
    }
}

/// True while the user types a command, and nothing else. Not for `read -e`: that can be a password.
fn atCommandLine() bool {
    if (!terminal or executing_builtin != 0 or _rl_echoing_p == 0) return false;
    if (rl_readline_state & reading_key == 0 or rl_readline_state & busy != 0) return false;
    const map = rl_get_keymap() orelse return false;
    return map == @as([*]KeymapEntry, &emacs_standard_keymap) or map == @as([*]KeymapEntry, &vi_insertion_keymap);
}

/// The line on the screen, when the cursor is at its end.
fn currentLine() ?[]const u8 {
    const text = rl_line_buffer orelse return null;
    if (rl_end < 0 or rl_end > state_mod.max_line or rl_point != rl_end) return null;
    return text[0..@intCast(rl_end)];
}

/// Did the line change? Then ask the daemon.
fn look() void {
    const line = currentLine() orelse {
        s.forget();
        return;
    };
    const history = where_history();
    const walked = last_history >= 0 and history != last_history;
    last_history = history;
    if (s.isFor(line)) {
        if (!on_screen and !s.empty()) dirty = true;
        return;
    }
    if (walked and line.len > 0) {
        // A line from the past needs no list.
        s.clear();
        s.typed(line);
        s.clear();
        return;
    }
    s.typed(line);
    const first = current_command_line_count == 0;
    // An empty second line of a command: nothing to say.
    if (line.len == 0 and !first) return;
    ask(line, first);
    dirty = true;
}

/// Hand a key to bash. Our text goes away first, unless the key only adds or removes a letter.
fn give(c: c_int) c_int {
    if (on_screen and !keepsText(c)) hide();
    if (c == '\r' or c == '\n') {
        // The line is done. No open socket while the command runs.
        s.forget();
        dirty = false;
        disconnect();
    }
    return c;
}

fn boundTo(c: c_int, function: Command) bool {
    const map = rl_get_keymap() orelse return false;
    const entry = map[@intCast(c)];
    return entry.type == 0 and entry.function == function;
}

fn keepsText(c: c_int) bool {
    if (c < 0x20 or c > 0x7f) return c == 8 and boundTo(c, &rl_rubout);
    return boundTo(c, &rl_insert) or boundTo(c, &rl_rubout);
}

/// A key while a suggestion is on screen. True when it was for us.
fn take(c: c_int, stream: ?*File) bool {
    switch (c) {
        '\t' => return pick(),
        // Enter picks a row only after the user moved to one. Else it runs the line.
        '\r' => return s.sel > 0 and pick(),
        0x05, 0x06 => return (boundTo(c, &rl_end_of_line) or boundTo(c, &rl_forward_char)) and change(s.takeGhost()),
        0x1b => return escape(stream),
        else => return false,
    }
}

fn pick() bool {
    const edit = s.takeRow() orelse return false;
    if (!change(edit)) return false;
    s.clear();
    return true;
}

/// Esc, or a key that starts with it.
fn escape(stream: ?*File) bool {
    var bytes: [keys.max_len]u8 = undefined;
    var n: usize = 0;
    const key: ?keys.Key = while (true) {
        switch (keys.find(bytes[0..n])) {
            .key => |k| break k,
            .other => break null,
            .more => {},
        }
        if (n == bytes.len or wait(fileno(stream), false, escape_ms) != .key) break null;
        const c = old_getc.?(stream);
        if (c < 0) break null;
        bytes[n] = @intCast(c);
        n += 1;
    };
    if (key) |k| if (useKey(k)) return true;
    // Only Esc: close the list. In vi mode Esc has its own job.
    if (n == 0 and s.n_rows > 0 and rl_get_keymap() == @as([*]KeymapEntry, &emacs_standard_keymap)) {
        s.hidden = true;
        s.clearList();
        show();
        return true;
    }
    // Not for us: bash reads these bytes after the Esc.
    for (bytes[0..n]) |b| _ = rl_stuff_char(b);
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

/// Change the line. One undo takes all of it back.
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
    _ = rl_begin_undo_group();
    if (e.drop > 0) {
        const from: c_int = @intCast(line.len - e.drop);
        _ = rl_delete_text(from, rl_end);
        rl_point = from;
    }
    _ = rl_insert_text(text_buf[0..len :0]);
    _ = rl_end_undo_group();
    return true;
}

// ---------------------------------------------------------------- the screen

fn write(bytes: []const u8) void {
    const fd = fileno(rl_outstream);
    var rest = bytes;
    while (rest.len > 0) {
        const n = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(n)) {
            .SUCCESS => rest = rest[n..],
            .INTR => {},
            else => return,
        }
    }
}

fn hide() void {
    if (!on_screen) return;
    on_screen = false;
    _ = fflush(rl_outstream);
    write(paint.wipe);
}

/// Draw what we have. The cursor is at the end of the line.
fn show() void {
    if (currentLine() == null) return;
    if (s.empty()) return hide();
    var lines: c_int = 0;
    var cols: c_int = 0;
    rl_get_screen_size(&lines, &cols);
    if (lines <= 0 or cols <= 0) return hide();
    var w: std.Io.Writer = .fixed(&draw_buf);
    paint.draw(&w, &s, &theme, .{
        .cols = @intCast(cols),
        .lines = @intCast(lines),
        .col = @intCast(@max(0, _rl_last_c_pos)),
        .used = @intCast(@max(0, _rl_vis_botlin) + 1),
    }) catch return hide();
    _ = fflush(rl_outstream);
    write(w.buffered());
    on_screen = true;
}

// ---------------------------------------------------------------- waiting

const Event = enum { key, daemon, time, signal, failed };

/// Wait for a key or for the daemon. A key goes first.
fn wait(key_fd: c_int, with_daemon: bool, ms: ?u32) Event {
    var fds = [_]linux.pollfd{
        .{ .fd = key_fd, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = conn, .events = linux.POLL.IN, .revents = 0 },
    };
    const n: usize = if (with_daemon and conn >= 0) 2 else 1;
    var limit: linux.timespec = undefined;
    if (ms) |m| limit = .{ .sec = m / 1000, .nsec = @as(isize, m % 1000) * 1_000_000 };

    // Signals are held back until poll sleeps. Else a Ctrl-C that comes right before it is missed.
    var old: linux.sigset_t = undefined;
    const all: linux.sigset_t = @splat(std.math.maxInt(std.meta.Child(linux.sigset_t)));
    _ = linux.sigprocmask(linux.SIG.BLOCK, &all, &old);
    const got = if (_rl_caught_signal != 0) null else linux.ppoll(&fds, n, if (ms != null) &limit else null, &old);
    _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);

    const rc = got orelse return .signal;
    // A key can come together with a Ctrl-C. The Ctrl-C goes first.
    if (_rl_caught_signal != 0) return .signal;
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .INTR => return .signal,
        else => return .failed,
    }
    if (rc == 0) return .time;
    // Also when the terminal is gone: bash sees that when it reads.
    if (fds[0].revents != 0) return .key;
    return .daemon;
}

// ---------------------------------------------------------------- the daemon

fn disconnect() void {
    if (conn >= 0) _ = linux.close(conn);
    conn = -1;
    in_len = 0;
}

fn connect() bool {
    if (conn >= 0) return true;
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (socket.len == 0 or socket.len >= addr.path.len) return false;
    @memcpy(addr.path[0..socket.len], socket);
    const made = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(made) != .SUCCESS) return false;
    conn = @intCast(made);
    // Scripts use small numbers for their own files. Stay out of their way.
    const high = linux.fcntl(conn, linux.F.DUPFD_CLOEXEC, 100);
    if (linux.errno(high) == .SUCCESS) {
        _ = linux.close(conn);
        conn = @intCast(high);
    }
    if (linux.errno(linux.connect(conn, &addr, @sizeOf(linux.sockaddr.un))) == .SUCCESS and isMine()) return true;
    disconnect();
    return false;
}

/// The other side must be our user. A socket made by someone else could answer anything.
fn isMine() bool {
    const Peer = extern struct { pid: i32, uid: u32, gid: u32 };
    var peer: Peer = undefined;
    var len: linux.socklen_t = @sizeOf(Peer);
    const rc = linux.getsockopt(conn, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&peer), &len);
    return linux.errno(rc) == .SUCCESS and len == @sizeOf(Peer) and peer.uid == linux.geteuid();
}

/// One message is one line: a letter, then the fields.
fn send(op: []const u8, fields: []const []const u8) bool {
    var fba: std.heap.FixedBufferAllocator = .init(&out_buf);
    const gpa = fba.allocator();
    var line = std.ArrayList(u8).initCapacity(gpa, out_buf.len) catch return false;
    line.appendSliceBounded(op) catch return false;
    for (fields) |field| wire.field(gpa, &line, field) catch return false;
    line.appendBounded('\n') catch return false;
    // The daemon can be gone since the last message. Then try once more.
    return push(line.items) or push(line.items);
}

fn push(bytes: []const u8) bool {
    if (!connect()) return false;
    const n = linux.sendto(conn, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
    if (linux.errno(n) == .SUCCESS and n == bytes.len) return true;
    disconnect();
    return false;
}

fn ask(line: []const u8, first: bool) void {
    var seq_buf: [20]u8 = undefined;
    const seq = std.fmt.bufPrint(&seq_buf, "{d}", .{s.seq}) catch return;
    var full_buf: [2 * state_mod.max_line]u8 = undefined;
    const full = withAliases(&full_buf, line);
    var letters_buf: [flags_buf.len + 3]u8 = undefined;
    // "p": one field per row. "s": this is bash. "n": not the first line of the command.
    const letters = std.fmt.bufPrint(&letters_buf, "ps{s}{s}", .{ flags, if (first) "" else "n" }) catch return;
    _ = send("s", &.{ seq, cwd, line, full, pidText(), letters });
}

/// "gco " is "git checkout " for the user. The daemon must know that. Empty when there is no alias.
fn withAliases(buf: []u8, line: []const u8) []const u8 {
    var seen: [8][64]u8 = undefined;
    var len: usize = 0;
    var full = line;
    // An alias can use another alias. One that uses itself ends the walk, like in the shell.
    for (0..seen.len) |i| {
        const end = std.mem.indexOfAny(u8, full, " \t\n") orelse break;
        if (end == 0 or end >= seen[0].len) break;
        const name = full[0..end];
        const known = for (seen[0..i]) |*old| {
            if (std.mem.eql(u8, std.mem.sliceTo(old, 0), name)) break true;
        } else false;
        if (known) break;
        @memcpy(seen[i][0..end], name);
        seen[i][end] = 0;
        const alias = find_alias(seen[i][0..end :0]) orelse break;
        const value = std.mem.span(alias.value orelse break);
        const rest = full.len - end;
        if (value.len + rest > buf.len) break;
        @memmove(buf[value.len..][0..rest], full[end..]);
        @memcpy(buf[0..value.len], value);
        len = value.len + rest;
        full = buf[0..len];
    }
    return buf[0..len];
}

/// Read what the daemon sent. True when there is something new to show.
fn receive() bool {
    const n = linux.read(conn, in_buf[in_len..].ptr, in_buf.len - in_len);
    switch (linux.errno(n)) {
        .SUCCESS => {},
        .INTR, .AGAIN => return false,
        else => {
            disconnect();
            return false;
        },
    }
    // The daemon is gone. The next line starts it again.
    if (n == 0) {
        disconnect();
        return false;
    }
    in_len += n;
    var new = false;
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, in_buf[0..in_len], from, '\n')) |end| {
        answered = true;
        if (s.answer(in_buf[from..end])) new = true;
        from = end + 1;
    }
    std.mem.copyForwards(u8, in_buf[0 .. in_len - from], in_buf[from..in_len]);
    in_len -= from;
    // A line this long is not from our daemon.
    if (in_len == in_buf.len) disconnect();
    return new;
}
