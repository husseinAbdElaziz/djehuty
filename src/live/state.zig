//! The grey text and the menu for the current line, in bash.
//! Same rules as in shell/zsh/.
//!
//! This runs inside the user's shell, so it doesn't allocate. All the memory is in here.

const std = @import("std");
const testing = std.testing;
const counts = @import("counts.zig");
const Source = counts.Source;
const rest = @import("rest.zig");
const Rest = rest.Rest;
const clean = rest.clean;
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

    ghost_rest: Rest = .{},
    source: Source = .history,
    /// What Tab adds: the rest of the word, from the daemon.
    next_rest: Rest = .{},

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

    counts: counts.Counts = .{},

    /// The text of the rows.
    store: [2 * wire.max_line]u8 = undefined,

    pub fn line(self: *const State) []const u8 {
        return self.line_buf[0..self.line_len];
    }

    pub fn ghost(self: *const State) []const u8 {
        return self.ghost_rest.text();
    }

    pub fn next(self: *const State) []const u8 {
        return self.next_rest.text();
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
        self.ghost_rest.clear();
        self.next_rest.clear();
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
        self.counts = .{};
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

        // Keep them when the user types what the grey text says.
        if (more) |letters| self.ghost_rest.typed(letters) else self.ghost_rest.clear();
        if (more != null and self.ghost().len > 0) self.next_rest.typed(more.?) else self.next_rest.clear();

        @memcpy(self.line_buf[0..now.len], now);
        self.line_len = now.len;
        self.known = true;
        self.seq += 1;
        // The line is empty again, so the letters we added are gone too.
        if (now.len == 0) self.counts.took = @splat(0);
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
            self.next_rest.set(fields.next() orelse "");
            return self.ghost().len > 0;
        }
        if (!std.mem.eql(u8, op, "s")) return false;

        const source = std.meta.stringToEnum(Source, fields.next() orelse "") orelse .history;
        // No new grey text, so keep the one the user is typing along with.
        if (new_ghost.len > 0) self.setGhost(new_ghost, source);
        self.clearList();
        const format = fields.next() orelse "";
        self.tab = if (std.mem.startsWith(u8, format, "pw")) .word else if (std.mem.eql(u8, format, "pt")) .suggest else .shell;
        if (new_ghost.len > 0 or self.ghost().len == 0) self.next_rest.set(if (self.tab == .word) format[2..] else "");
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
        self.ghost_rest.set(field);
        self.source = source;
        if (self.ghost().len > 0) self.counts.show(source);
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
        if (text.len > drop) self.counts.take(.list, text[drop..]);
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
                self.counts.take(if (self.ghost().len > 0) self.source else .list, std.mem.trimEnd(u8, self.next(), " "));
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
        self.counts.take(self.source, self.ghost());
        return .{ .drop = 0, .text = self.ghost() };
    }

    pub fn takeWord(self: *State) ?Edit {
        const all = self.ghost();
        if (all.len == 0) return null;
        const from = std.mem.indexOfNone(u8, all, " \t\n") orelse 0;
        const to = std.mem.indexOfAnyPos(u8, all, from, " \t\n") orelse all.len;
        self.counts.take(self.source, all[0..to]);
        return .{ .drop = 0, .text = all[0..to] };
    }

    /// Writes the counts and resets them.
    pub fn takeCounts(self: *State, out: *std.Io.Writer) std.Io.Writer.Error!void {
        defer self.counts = .{};
        try self.counts.write(out);
    }
};

/// For the tests: the daemon's answer for the current line.
pub fn testAnswer(s: *State, comptime fields: []const u8) !bool {
    var buf: [1024]u8 = undefined;
    return s.answer(try std.fmt.bufPrint(&buf, "s\t{d}\t" ++ fields, .{s.seq}));
}

const git_ch = "eckout\tspec\tp\t2\ts\x02checkout\x02\x02Switch branches\ts\x02cherry-pick\x02\x02Apply commits";

fn typedGitCh(s: *State) !void {
    s.* = .{};
    s.typed("git ch");
    try testing.expect(try testAnswer(s, git_ch));
}

test "an answer gives the grey text and the rows" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    try typedGitCh(s);
    try testing.expectEqualStrings("eckout", s.ghost());
    try testing.expectEqual(2, s.list().len);
    try testing.expectEqualStrings("cherry-pick", s.list()[1].text);
    try testing.expectEqualStrings("cherry-pick", s.list()[1].label);
    try testing.expectEqualStrings("Apply commits", s.list()[1].desc);
    try testing.expectEqualStrings("ch", s.word());
}

test "an old answer is dropped" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    try typedGitCh(s);
    s.typed("git che");
    var buf: [64]u8 = undefined;
    try testing.expect(!s.answer(try std.fmt.bufPrint(&buf, "s\t{d}\told\thistory\tp", .{s.seq - 1})));
    try testing.expectEqualStrings("ckout", s.ghost());
}

test "typing on keeps what still fits" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    try typedGitCh(s);
    s.typed("git chec");
    try testing.expectEqualStrings("kout", s.ghost());
    try testing.expectEqual(1, s.list().len);
    try testing.expectEqualStrings("chec", s.word());

    // A different letter than the grey text.
    try typedGitCh(s);
    s.typed("git cher");
    try testing.expectEqualStrings("", s.ghost());
    try testing.expectEqualStrings("cherry-pick", s.list()[0].text);

    // Delete a letter and the rows stay. Start a new word and they go.
    s.typed("git c");
    try testing.expectEqual(1, s.list().len);
    s.typed("git c ");
    try testing.expectEqual(0, s.list().len);
}

test "taking a row replaces the word, and a folder gets no space" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    try typedGitCh(s);
    // Down goes around, and Up from the first row goes back to typing.
    s.down();
    s.down();
    const edit = s.takeRow().?;
    try testing.expectEqual(2, edit.drop);
    try testing.expectEqualStrings("cherry-pick", edit.text);
    try testing.expect(edit.space);
    s.down();
    try testing.expectEqual(1, s.sel);
    try testing.expect(s.up());
    try testing.expect(!s.up());

    s.typed("ls s");
    try testing.expect(try testAnswer(s, "\t\tp\t1\td\x02src/\x02\x02folder"));
    try testing.expect(!s.takeRow().?.space);
}

test "Tab only takes a picked row, unless the setting says more" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    const rows = "\tpt\t3\th\x02claude init\x02\x02history\tc\x02claude\x02\x02";
    s.typed("cla");
    try testing.expect(try testAnswer(s, "ude\thistory\tp\t3\th\x02claude init\x02\x02history"));
    try testing.expectEqual(null, s.takeTab());
    s.down();
    try testing.expectEqualStrings("claude init", s.takeTab().?.text);

    s.typed("clau");
    s.typed("cla");
    // The second row says the same as the grey text, so it adds the space.
    try testing.expect(try testAnswer(s, "ude\thistory" ++ rows));
    const same = s.takeTab().?;
    try testing.expectEqualStrings("claude", same.text);
    try testing.expect(same.space);

    s.typed("clau");
    s.typed("cla");
    try testing.expect(try testAnswer(s, "ng -v\thistory" ++ rows));
    const grey = s.takeTab().?;
    try testing.expectEqualStrings("ng -v", grey.text);
    try testing.expectEqual(0, grey.drop);
    s.down();
    try testing.expectEqualStrings("claude init", s.takeTab().?.text);
    // After Esc, Tab is for bash.
    s.hidden = true;
    s.clearList();
    try testing.expectEqual(null, s.takeTab());
    s.hidden = false;

    s.typed("clau");
    s.typed("cla");
    try testing.expect(try testAnswer(s, "\t" ++ rows));
    try testing.expectEqualStrings("claude init", s.takeTab().?.text);
}

test "a word of the grey text" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    s.typed("git");
    try testing.expect(try testAnswer(s, " commit -m x\thistory\tp"));
    try testing.expectEqualStrings(" commit", s.takeWord().?.text);
    try testing.expectEqualStrings(" commit -m x", s.takeGhost().?.text);

    var buf: [100]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.takeCounts(&w);
    try testing.expectEqualStrings("history:1:19", w.buffered());
}

test "text of the model does not replace grey text, and Esc keeps the list away" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    try typedGitCh(s);
    var buf: [64]u8 = undefined;
    try testing.expect(!s.answer(try std.fmt.bufPrint(&buf, "a\t{d}\tmodel", .{s.seq})));
    s.typed("git x");
    try testing.expect(s.answer(try std.fmt.bufPrint(&buf, "a\t{d}\tmodel", .{s.seq})));
    try testing.expectEqualStrings("model", s.ghost());

    s.hidden = true;
    try testing.expect(try testAnswer(s, git_ch));
    try testing.expectEqual(0, s.list().len);
    s.newPrompt();
    try testing.expect(!s.hidden);
}

test "Tab completes the current word" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    s.typed("cl");
    try testing.expect(try testAnswer(s, "aude init\thistory\tpwaude \t2\tc\x02clang\x02\x02"));
    // Typing along keeps the rest of the word.
    s.typed("cla");
    try testing.expectEqualStrings("ude ", s.takeTab().?.text);
    s.typed("clx");
    try testing.expectEqual(null, s.takeTab());

    // No word yet: go to the first row, and then take it.
    s.typed("git ");
    try testing.expect(try testAnswer(s, "\t\tpw\t0\ts\x02status\x02\x02"));
    try testing.expect(s.tabPicks());
    s.down();
    try testing.expect(!s.tabPicks());
    try testing.expectEqualStrings("status", s.takeTab().?.text);

    s.typed("cla");
    try testing.expect(try testAnswer(s, "ude\thistory\tpwude "));
    s.hidden = true;
    try testing.expectEqual(null, s.takeTab());
}
