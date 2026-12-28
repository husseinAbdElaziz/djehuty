//! The grey text and the menu for the current line, in bash.
//! Same rules as in shell/djehuty.zsh.
//!
//! This runs inside the user's shell, so it doesn't allocate. All the memory is in here.

const std = @import("std");
const sanitize = @import("../sanitize.zig");
const wire = @import("../wire.zig");

/// Longer lines aren't worth a request.
pub const max_line = 2000;
const max_rows = 64;
/// Separates the parts of a row. See `reply` in src/daemon/suggest.zig.
const row_sep = "\x02";

pub const Row = struct {
    kind: u8,
    /// What goes on the line.
    text: []const u8,
    /// What the menu shows.
    label: []const u8,
    desc: []const u8,
};

/// Where a text came from, for `djehuty stats`.
pub const Source = enum { history, reuse, next, spec, smart, menu, list, ai };

/// Removes `drop` bytes from the end of the line, then adds `text`.
pub const Edit = struct { drop: usize, text: []const u8, space: bool = false };

pub const State = struct {
    menu_on: bool = true,
    /// suggest.tab in the config, comes with each answer.
    tab: enum { word, suggest, shell } = .shell,

    /// The line the answers below are for.
    line_buf: [max_line]u8 = undefined,
    line_len: usize = 0,
    /// False until we ask something for this command line.
    known: bool = false,
    /// Goes up with each request, so we can tell which answers are old.
    seq: u64 = 0,

    ghost_buf: [4096]u8 = undefined,
    ghost_from: usize = 0,
    ghost_to: usize = 0,
    source: Source = .history,
    /// What Tab adds: the rest of the word, from the daemon.
    next_buf: [4096]u8 = undefined,
    next_from: usize = 0,
    next_to: usize = 0,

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
    /// The box doesn't get narrower while you type a word.
    min_name: usize = 0,
    min_desc: usize = 0,
    /// Hash of the line before that word.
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

    pub fn next(self: *const State) []const u8 {
        return self.next_buf[self.next_from..self.next_to];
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
        self.next_to = self.next_from;
    }

    /// For a new command line, or when the cursor leaves the end of this one.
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

    /// The line changed. Keeps what still fits, so the screen reacts right away.
    /// The daemon's answer replaces it.
    pub fn typed(self: *State, now: []const u8) void {
        std.debug.assert(now.len <= max_line);
        const old = self.line();
        const more: ?[]const u8 = if (self.known and now.len > old.len and std.mem.startsWith(u8, now, old)) now[old.len..] else null;
        const less = self.known and now.len < old.len and std.mem.startsWith(u8, old, now) and old.len - now.len <= self.tok;

        if (more != null and std.mem.indexOfAny(u8, more.?, " \t\n") == null) {
            // More letters of the same word, so drop the rows that don't fit any more.
            self.tok += more.?.len;
            self.filter(now[now.len - @min(self.tok, now.len) ..]);
        } else if (less) {
            // Letters were deleted, so the rows still fit.
            self.tok -= old.len - now.len;
            self.sel = 0;
        } else self.clearList();

        if (more != null and std.mem.startsWith(u8, self.ghost(), more.?)) {
            // The user types what the grey text says.
            self.ghost_from += more.?.len;
        } else self.ghost_to = self.ghost_from;
        if (more != null and self.ghost().len > 0 and std.mem.startsWith(u8, self.next(), more.?)) {
            self.next_from += more.?.len;
        } else self.next_to = self.next_from;

        @memcpy(self.line_buf[0..now.len], now);
        self.line_len = now.len;
        self.known = true;
        self.seq += 1;
        // The line is empty again, so the letters we added are gone too.
        if (now.len == 0) self.took = @splat(0);
    }

    fn filter(self: *State, start: []const u8) void {
        var n: usize = 0;
        for (self.list()) |row| {
            const fits = std.mem.startsWith(u8, row.text, start) and row.text.len > start.len;
            // A folder in another place matches anywhere in its name.
            const jump = row.kind == 'j' and std.ascii.findIgnoreCase(row.label, start) != null;
            if (!fits and !jump) continue;
            self.rows[n] = row;
            n += 1;
        }
        self.n_rows = n;
        self.sel = 0;
        self.top = 0;
    }

    /// Reads one line from the daemon. True when there's something new to show.
    pub fn answer(self: *State, text: []const u8) bool {
        var fields = std.mem.splitScalar(u8, text, '\t');
        const op = fields.first();
        const seq = std.fmt.parseInt(u64, fields.next() orelse return false, 10) catch return false;
        if (seq != self.seq or !self.known) return false;
        const new_ghost = fields.next() orelse return false;

        if (std.mem.eql(u8, op, "a")) {
            // A late model answer must not replace text that's already there.
            if (self.ghost().len > 0) return false;
            self.setGhost(new_ghost, .ai);
            self.setNext(fields.next() orelse "");
            return self.ghost().len > 0;
        }
        if (!std.mem.eql(u8, op, "s")) return false;

        const source = std.meta.stringToEnum(Source, fields.next() orelse "") orelse .history;
        // No new grey text, so keep the one the user is typing along with.
        if (new_ghost.len > 0) self.setGhost(new_ghost, source);
        self.clearList();
        const format = fields.next() orelse "";
        self.tab = if (std.mem.startsWith(u8, format, "pw")) .word else if (std.mem.eql(u8, format, "pt")) .suggest else .shell;
        if (new_ghost.len > 0 or self.ghost().len == 0) self.setNext(if (self.tab == .word) format[2..] else "");
        // We only read the format with one field per row.
        if (!std.mem.startsWith(u8, format, "p") or !self.menu_on or self.hidden) return true;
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

        // A new word, so the box can change its size.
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
        // `text` can be a part of this buffer.
        std.mem.copyForwards(u8, self.ghost_buf[0..text.len], text);
        self.source = source;
        if (text.len > 0) self.shown[@backingInt(source)] = 1;
    }

    fn setNext(self: *State, field: []const u8) void {
        var fba: std.heap.FixedBufferAllocator = .init(&self.next_buf);
        const text = clean(fba.allocator(), field) orelse "";
        self.next_from = 0;
        self.next_to = text.len;
        // `text` can be a part of this buffer.
        std.mem.copyForwards(u8, self.next_buf[0..text.len], text);
    }

    pub fn down(self: *State) void {
        if (self.n_rows > 0) self.sel = self.sel % self.n_rows + 1;
    }

    /// False when no row was picked, so the key goes to the shell history.
    pub fn up(self: *State) bool {
        if (self.n_rows == 0 or self.sel == 0) return false;
        self.sel -= 1;
        return true;
    }

    /// Takes the picked row, or the first one.
    pub fn takeRow(self: *State) ?Edit {
        if (self.n_rows == 0) return null;
        const text = self.rows[if (self.sel > 0) self.sel - 1 else 0].text;
        const drop = @min(self.tok, self.line_len);
        if (text.len > drop) self.count(.list, text[drop..]);
        // No space after a folder or "--flag=", because more text comes right after it.
        return .{ .drop = drop, .text = text, .space = !std.mem.endsWith(u8, text, "/") and !std.mem.endsWith(u8, text, "=") };
    }

    /// For Tab: the picked row. Null when the key is for bash.
    /// The setting can also give it the current word, or the grey text or first row.
    pub fn takeTab(self: *State) ?Edit {
        if (self.sel == 0) switch (self.tab) {
            .shell => return null,
            .word => {
                if (self.hidden) return null;
                if (self.next().len == 0) return self.takeWord();
                self.count(if (self.ghost().len > 0) self.source else .list, std.mem.trimEnd(u8, self.next(), " "));
                return .{ .drop = 0, .text = self.next() };
            },
            .suggest => {},
        };
        // After Esc, Tab is for bash.
        if (self.sel > 0 or self.ghost().len == 0 or self.hidden) return self.takeRow();
        // When a row says the same, take the row: it also adds the space.
        for (self.list(), 1..) |row, i| {
            const typed_part = self.word();
            if (row.text.len != typed_part.len + self.ghost().len) continue;
            if (!std.mem.startsWith(u8, row.text, typed_part) or !std.mem.endsWith(u8, row.text, self.ghost())) continue;
            self.sel = i;
            return self.takeRow();
        }
        return self.takeGhost();
    }

    /// No word yet, so Tab goes to the first row. The next Tab takes it.
    pub fn tabPicks(self: *const State) bool {
        return self.tab == .word and !self.hidden and self.sel == 0 and self.n_rows > 0 and self.ghost().len == 0 and self.next().len == 0;
    }

    pub fn takeGhost(self: *State) ?Edit {
        if (self.ghost().len == 0) return null;
        self.count(self.source, self.ghost());
        return .{ .drop = 0, .text = self.ghost() };
    }

    pub fn takeWord(self: *State) ?Edit {
        const all = self.ghost();
        if (all.len == 0) return null;
        const from = std.mem.indexOfNone(u8, all, " \t\n") orelse 0;
        const to = std.mem.indexOfAnyPos(u8, all, from, " \t\n") orelse all.len;
        self.count(self.source, all[0..to]);
        return .{ .drop = 0, .text = all[0..to] };
    }

    /// Counts letters the user didn't have to type. We only keep the number.
    fn count(self: *State, source: Source, text: []const u8) void {
        self.took[@backingInt(source)] +|= @intCast(std.unicode.utf8CountCodepoints(text) catch text.len);
    }

    /// Writes the counts, like "history:1:12,list:0:4", and resets them.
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

/// Undoes the escapes and drops control characters. Null when there's no room left.
fn clean(gpa: std.mem.Allocator, field: []const u8) ?[]const u8 {
    return sanitize.inPlace(wire.unescape(gpa, field) catch return null);
}
