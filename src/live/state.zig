//! What bash has to offer for the line that is typed: the grey text and the list.
//! The same rules as in shell/djehuty.zsh.
//!
//! This runs inside the user's shell. So it asks for no memory: all of it is in here.

const std = @import("std");
const sanitize = @import("../sanitize.zig");
const wire = @import("../wire.zig");

/// Longer lines are not worth a request.
pub const max_line = 2000;
const max_rows = 64;
/// Goes between the parts of a row. See `reply` in src/daemon/suggest.zig.
const row_sep = "\x02";

pub const Row = struct {
    kind: u8,
    /// What goes on the line.
    text: []const u8,
    /// What the list shows.
    label: []const u8,
    desc: []const u8,
};

/// Which part of djehuty a text came from. For `djehuty stats`.
pub const Source = enum { history, reuse, next, spec, smart, menu, list, ai };

/// A change to the line: take `drop` bytes off its end, then add `text`.
pub const Edit = struct { drop: usize, text: []const u8, space: bool = false };

pub const State = struct {
    menu_on: bool = true,

    /// The line the answers below are for.
    line_buf: [max_line]u8 = undefined,
    line_len: usize = 0,
    /// False: nothing was asked yet for this command line.
    known: bool = false,
    /// Goes up with each request. An answer with another number is an old one.
    seq: u64 = 0,

    ghost_buf: [4096]u8 = undefined,
    ghost_from: usize = 0,
    ghost_to: usize = 0,
    source: Source = .history,

    rows: [max_rows]Row = undefined,
    n_rows: usize = 0,
    /// Length of the word that a row replaces.
    tok: usize = 0,
    /// The picked row. 0 means none.
    sel: usize = 0,
    /// First row on screen, from 0.
    top: usize = 0,
    /// True after Esc, until the next command line.
    hidden: bool = false,
    /// The box does not get narrower while one word is typed.
    min_name: usize = 0,
    min_desc: usize = 0,
    /// The line before that word.
    head: u64 = 0,

    shown: [n_sources]u32 = @splat(0),
    took: [n_sources]u32 = @splat(0),

    /// The text of the rows.
    store: [2 * wire.max_line]u8 = undefined,

    const n_sources = std.enums.values(Source).len;

    pub fn line(self: *const State) []const u8 {
        return self.line_buf[0..self.line_len];
    }

    pub fn ghost(self: *const State) []const u8 {
        return self.ghost_buf[self.ghost_from..self.ghost_to];
    }

    pub fn list(self: *const State) []const Row {
        return self.rows[0..self.n_rows];
    }

    /// The word being typed.
    pub fn word(self: *const State) []const u8 {
        return self.line()[self.line_len - @min(self.tok, self.line_len) ..];
    }

    pub fn empty(self: *const State) bool {
        return self.ghost().len == 0 and self.n_rows == 0;
    }

    pub fn clearList(self: *State) void {
        self.n_rows = 0;
        self.sel = 0;
        self.top = 0;
        self.tok = 0;
    }

    pub fn clear(self: *State) void {
        self.clearList();
        self.ghost_from = 0;
        self.ghost_to = 0;
    }

    /// A new command line starts, or the cursor left the end of this one.
    pub fn forget(self: *State) void {
        self.clear();
        self.known = false;
        self.line_len = 0;
        self.seq += 1;
    }

    pub fn newPrompt(self: *State) void {
        self.forget();
        self.hidden = false;
        self.shown = @splat(0);
        self.took = @splat(0);
        self.min_name = 0;
        self.min_desc = 0;
        self.head = 0;
    }

    pub fn isFor(self: *const State, now: []const u8) bool {
        return self.known and std.mem.eql(u8, self.line(), now);
    }

    /// The line changed. Keep what still fits, so the screen reacts at once.
    /// The answer of the daemon replaces it.
    pub fn typed(self: *State, now: []const u8) void {
        std.debug.assert(now.len <= max_line);
        const old = self.line();
        const more: ?[]const u8 = if (self.known and now.len > old.len and std.mem.startsWith(u8, now, old)) now[old.len..] else null;
        const less = self.known and now.len < old.len and std.mem.startsWith(u8, old, now) and old.len - now.len <= self.tok;

        if (more != null and std.mem.indexOfAny(u8, more.?, " \t\n") == null) {
            // More letters of the same word: drop the rows that do not fit any more.
            self.tok += more.?.len;
            self.filter(now[now.len - @min(self.tok, now.len) ..]);
        } else if (less) {
            // Letters deleted: the rows still fit.
            self.tok -= old.len - now.len;
            self.sel = 0;
        } else self.clearList();

        if (more != null and std.mem.startsWith(u8, self.ghost(), more.?)) {
            // The user types what the grey text says.
            self.ghost_from += more.?.len;
        } else self.ghost_to = self.ghost_from;

        @memcpy(self.line_buf[0..now.len], now);
        self.line_len = now.len;
        self.known = true;
        self.seq += 1;
        // An empty line again: the letters that were taken are gone too.
        if (now.len == 0) self.took = @splat(0);
    }

    fn filter(self: *State, start: []const u8) void {
        var n: usize = 0;
        for (self.list()) |row| {
            const fits = std.mem.startsWith(u8, row.text, start) and row.text.len > start.len;
            // A folder somewhere else stays when the letters are anywhere in its name.
            const jump = row.kind == 'j' and std.ascii.findIgnoreCase(row.label, start) != null;
            if (!fits and !jump) continue;
            self.rows[n] = row;
            n += 1;
        }
        self.n_rows = n;
        self.sel = 0;
        self.top = 0;
    }

    /// One line from the daemon. True when there is something new to show.
    pub fn answer(self: *State, text: []const u8) bool {
        var fields = std.mem.splitScalar(u8, text, '\t');
        const op = fields.first();
        const seq = std.fmt.parseInt(u64, fields.next() orelse return false, 10) catch return false;
        if (seq != self.seq or !self.known) return false;
        const new_ghost = fields.next() orelse return false;

        if (std.mem.eql(u8, op, "a")) {
            // The model is late. It must not replace a text that is already there.
            if (self.ghost().len > 0) return false;
            self.setGhost(new_ghost, .ai);
            return self.ghost().len > 0;
        }
        if (!std.mem.eql(u8, op, "s")) return false;

        const source = std.meta.stringToEnum(Source, fields.next() orelse "") orelse .history;
        // No new grey text: keep the one the user is typing along with.
        if (new_ghost.len > 0) self.setGhost(new_ghost, source);
        self.clearList();
        // Only the format with one field for each row.
        if (!std.mem.eql(u8, fields.next() orelse "", "p") or !self.menu_on or self.hidden) return true;
        const tok = std.fmt.parseInt(usize, fields.next() orelse return true, 10) catch return true;
        if (tok > self.line_len) return true;
        self.tok = tok;

        var fba: std.heap.FixedBufferAllocator = .init(&self.store);
        while (fields.next()) |field| {
            if (self.n_rows == max_rows) break;
            var parts = std.mem.splitSequence(u8, field, row_sep);
            const kind = parts.first();
            if (kind.len != 1) continue;
            const row_text = clean(fba.allocator(), parts.next() orelse continue) orelse break;
            const label = clean(fba.allocator(), parts.next() orelse "") orelse break;
            const desc = clean(fba.allocator(), parts.next() orelse "") orelse break;
            if (row_text.len == 0) continue;
            self.rows[self.n_rows] = .{ .kind = kind[0], .text = row_text, .label = if (label.len > 0) label else row_text, .desc = desc };
            self.n_rows += 1;
        }

        // A new word: the box may get a new size.
        const head = std.hash.Wyhash.hash(0, self.line()[0 .. self.line_len - tok]);
        if (head != self.head) {
            self.head = head;
            self.min_name = 0;
            self.min_desc = 0;
        }
        return true;
    }

    fn setGhost(self: *State, field: []const u8, source: Source) void {
        var fba: std.heap.FixedBufferAllocator = .init(&self.ghost_buf);
        const text = clean(fba.allocator(), field) orelse "";
        self.ghost_from = 0;
        self.ghost_to = text.len;
        // The text can sit anywhere in the buffer.
        std.mem.copyForwards(u8, self.ghost_buf[0..text.len], text);
        self.source = source;
        if (text.len > 0) self.shown[@backingInt(source)] = 1;
    }

    pub fn down(self: *State) void {
        if (self.n_rows > 0) self.sel = self.sel % self.n_rows + 1;
    }

    /// False: no row was picked, so the key is for the shell history.
    pub fn up(self: *State) bool {
        if (self.n_rows == 0 or self.sel == 0) return false;
        self.sel -= 1;
        return true;
    }

    /// Put the picked row on the line, or the first one.
    pub fn takeRow(self: *State) ?Edit {
        if (self.n_rows == 0) return null;
        const text = self.rows[if (self.sel > 0) self.sel - 1 else 0].text;
        const drop = @min(self.tok, self.line_len);
        if (text.len > drop) self.count(.list, text[drop..]);
        // A folder or "--flag=" wants more text right after it.
        return .{ .drop = drop, .text = text, .space = !std.mem.endsWith(u8, text, "/") and !std.mem.endsWith(u8, text, "=") };
    }

    pub fn takeGhost(self: *State) ?Edit {
        if (self.ghost().len == 0) return null;
        self.count(self.source, self.ghost());
        return .{ .drop = 0, .text = self.ghost() };
    }

    /// Take one word of the grey text.
    pub fn takeWord(self: *State) ?Edit {
        const all = self.ghost();
        if (all.len == 0) return null;
        const from = std.mem.indexOfNone(u8, all, " \t\n") orelse 0;
        const to = std.mem.indexOfAnyPos(u8, all, from, " \t\n") orelse all.len;
        self.count(self.source, all[0..to]);
        return .{ .drop = 0, .text = all[0..to] };
    }

    /// The user did not have to type these letters. Only the number is kept.
    fn count(self: *State, source: Source, text: []const u8) void {
        self.took[@backingInt(source)] +|= @intCast(std.unicode.utf8CountCodepoints(text) catch text.len);
    }

    /// The numbers of this command line, like "history:1:12,list:0:4". Then they start again.
    pub fn takeCounts(self: *State, out: *std.Io.Writer) std.Io.Writer.Error!void {
        defer {
            self.shown = @splat(0);
            self.took = @splat(0);
        }
        var first = true;
        for (std.enums.values(Source), self.shown, self.took) |source, shown, took| {
            if (shown + took == 0) continue;
            try out.print("{s}{s}:{d}:{d}", .{ if (first) "" else ",", @tagName(source), shown, took });
            first = false;
        }
    }
};

/// Undo the escapes and drop what can drive a terminal. Null when there is no room left.
fn clean(gpa: std.mem.Allocator, field: []const u8) ?[]const u8 {
    return sanitize.inPlace(wire.unescape(gpa, field) catch return null);
}
