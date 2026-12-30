//! Draws the grey text after the cursor and the menu under it.
//! Looks the same as `_dj_render` in shell/zsh/menu.zsh.
//!
//! One row:   ▌▸ src/        folder ▐
//!            | |  |           |     +- scroll bar
//!            | |  name        description
//!            | icon
//!            mark of the picked row

const std = @import("std");
const testing = std.testing;
const Writer = std.Io.Writer;
const state = @import("state.zig");
const State = state.State;

/// bash uses this function too, so we agree on how wide a letter is.
extern fn wcwidth(c_int) c_int;

pub const Color = union(enum) {
    none,
    table: u8,
    rgb: [3]u8,

    /// "236", "#ff8800" or "red". Like in zsh.
    pub fn parse(text: []const u8) Color {
        if (std.fmt.parseInt(u8, text, 10)) |n| return .{ .table = n } else |_| {}
        const names = [_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" };
        for (names, 0..) |name, i| if (std.mem.eql(u8, name, text)) return .{ .table = @intCast(i) };
        if (text.len == 7 and text[0] == '#') {
            const n = std.fmt.parseInt(u24, text[1..], 16) catch return .none;
            return .{ .rgb = .{ @truncate(n >> 16), @truncate(n >> 8), @truncate(n) } };
        }
        return .none;
    }

    /// `layer` is 38 for the text and 48 for the background.
    fn write(self: Color, w: *Writer, layer: u8) Writer.Error!void {
        switch (self) {
            .none => {},
            .table => |n| try w.print("\x1b[{d};5;{d}m", .{ layer, n }),
            .rgb => |c| try w.print("\x1b[{d};2;{d};{d};{d}m", .{ layer, c[0], c[1], c[2] }),
        }
    }
};

/// How the grey text looks: "fg=8", "fg=244,underline", ...
pub const Look = struct {
    fg: Color = .none,
    bg: Color = .none,
    bold: bool = false,
    underline: bool = false,
    standout: bool = false,

    pub fn parse(text: []const u8) Look {
        var look: Look = .{};
        var parts = std.mem.splitScalar(u8, text, ',');
        while (parts.next()) |p| {
            if (std.mem.startsWith(u8, p, "fg=")) look.fg = .parse(p[3..]);
            if (std.mem.startsWith(u8, p, "bg=")) look.bg = .parse(p[3..]);
            if (std.mem.eql(u8, p, "bold")) look.bold = true;
            if (std.mem.eql(u8, p, "underline")) look.underline = true;
            if (std.mem.eql(u8, p, "standout")) look.standout = true;
        }
        return look;
    }

    fn write(self: Look, w: *Writer) Writer.Error!void {
        if (self.bold) try w.writeAll("\x1b[1m");
        if (self.underline) try w.writeAll("\x1b[4m");
        if (self.standout) try w.writeAll("\x1b[7m");
        try self.bg.write(w, 48);
        try self.fg.write(w, 38);
    }
};

pub const Theme = struct {
    ghost: Look = .{ .fg = .{ .table = 8 } },
    rows: usize = 8,
    bg: Color = .{ .table = 236 },
    fg: Color = .{ .table = 252 },
    dim: Color = .{ .table = 245 },
    match: Color = .{ .table = 222 },
    sel_bg: Color = .{ .table = 61 },
    sel_fg: Color = .{ .table = 255 },
};

pub const Screen = struct {
    cols: usize,
    lines: usize,
    /// The column of the cursor, from 0.
    col: usize,
    /// How many lines the prompt and the typed text take.
    used: usize,
};

fn icon(kind: u8) struct { []const u8, u8 } {
    return switch (kind) {
        'c' => .{ "$", 81 },
        's' => .{ "›", 141 },
        'f' => .{ "-", 179 },
        'F' => .{ "·", 250 },
        'd' => .{ "▸", 75 },
        'b' => .{ "*", 114 },
        'B' => .{ "●", 114 },
        'r' => .{ "@", 209 },
        'x' => .{ "▶", 150 },
        'o' => .{ "@", 209 },
        'h', 'w' => .{ "↺", 245 },
        'j' => .{ "↗", 75 },
        else => .{ " ", 252 },
    };
}

/// Walks over a text letter by letter, with the width of each one.
const Letters = struct {
    text: []const u8,
    at: usize = 0,

    const Letter = struct { bytes: []const u8, cells: usize };

    fn next(self: *Letters) ?Letter {
        if (self.at >= self.text.len) return null;
        const c = self.text[self.at];
        // Broken UTF-8.
        const bad: Letter = .{ .bytes = "?", .cells = 1 };
        const len = std.unicode.utf8ByteSequenceLength(c) catch {
            self.at += 1;
            return bad;
        };
        if (self.at + len > self.text.len) {
            self.at = self.text.len;
            return bad;
        }
        const bytes = self.text[self.at..][0..len];
        self.at += len;
        // A line break or a tab would break the box.
        if (c == '\n') return .{ .bytes = "↵", .cells = 1 };
        if (c < 0x20 or c == 0x7f) return .{ .bytes = " ", .cells = 1 };
        if (c < 0x80) return .{ .bytes = bytes, .cells = 1 };
        const letter = std.unicode.utf8Decode(bytes) catch return bad;
        const width = wcwidth(letter);
        // wcwidth returns -1 for a letter it doesn't know.
        return .{ .bytes = bytes, .cells = if (width < 0) 1 else @intCast(width) };
    }
};

pub fn cells(text: []const u8) usize {
    var n: usize = 0;
    var it: Letters = .{ .text = text };
    while (it.next()) |letter| n += letter.cells;
    return n;
}

/// Writes at most `width` cells, with "…" when the text is cut. Returns the cells used.
/// After `mark` bytes the color changes to `rest`.
fn writeCut(w: *Writer, text: []const u8, width: usize, mark: usize, rest: Color) Writer.Error!usize {
    if (width == 0) return 0;
    const room = if (cells(text) > width) width - 1 else width;
    var used: usize = 0;
    var it: Letters = .{ .text = text };
    var marked = mark > 0;
    while (true) {
        if (marked and it.at >= mark) {
            try w.writeAll("\x1b[22m");
            try rest.write(w, 38);
            marked = false;
        }
        const letter = it.next() orelse return used;
        if (used + letter.cells > room) break;
        try w.writeAll(letter.bytes);
        used += letter.cells;
    }
    if (marked) {
        try w.writeAll("\x1b[22m");
        try rest.write(w, 38);
    }
    try w.writeAll("…");
    return used + 1;
}

/// Clears everything after the cursor, because it's all ours.
pub const wipe = "\x1b[J";

/// The cursor ends where it was.
pub fn draw(w: *Writer, s: *State, theme: *const Theme, screen: Screen) Writer.Error!void {
    // With ?2026 the terminal shows it all at once. Terminals that don't know it ignore it.
    try w.writeAll("\x1b[?2026h" ++ wipe);
    const box = layout(s, theme, screen);
    if (box) |b| {
        // Make room first. At the bottom of the screen this scrolls up.
        for (0..b.rows) |_| try w.writeAll("\x1bD");
        try w.print("\x1b[{d}A", .{b.rows});
    }
    // Save the cursor and turn off line wrap, so a wrong width can't break the lines below.
    try w.writeAll("\x1b7\x1b[?7l");
    if (s.ghost().len > 0 and screen.col < screen.cols) {
        try theme.ghost.write(w);
        _ = try writeCut(w, s.ghost(), screen.cols - screen.col, 0, .none);
        try w.writeAll("\x1b[0m");
    }
    if (box) |b| for (0..b.rows) |i| try drawRow(w, s, theme, b, i);
    try w.writeAll("\x1b[?7h\x1b8\x1b[?2026l");
}

const Box = struct { rows: usize, name: usize, desc: usize, gap: usize, indent: usize, bar_from: usize, bar_to: usize };

/// Null when the box doesn't fit.
fn layout(s: *State, theme: *const Theme, screen: Screen) ?Box {
    const n = s.n_rows;
    const rows = @min(n, theme.rows, screen.lines -| @max(3, screen.used + 1));
    if (rows == 0) return null;
    if (s.sel > 0 and s.sel - 1 < s.top) s.top = s.sel - 1;
    if (s.sel > s.top + rows) s.top = s.sel - rows;
    s.top = @min(s.top, n - rows);

    // The columns only grow while you type a word, so the box doesn't jump.
    var name = s.min_name;
    var desc = s.min_desc;
    for (s.list()[s.top..][0..rows]) |row| {
        name = @max(name, cells(row.label));
        desc = @max(desc, cells(row.desc));
    }
    const max = screen.cols -| 2;
    if (max < 16) return null;
    name = @min(name, 44, max - 5);
    var gap: usize = if (desc > 0) 2 else 0;
    // 3 cells before the name (mark, icon, space) and 1 at the end (scroll bar).
    desc = @min(desc, max -| (name + gap + 4));
    if (desc < 4) {
        desc = 0;
        gap = 0;
    }
    s.min_name = name;
    s.min_desc = desc;
    const width = 3 + name + gap + desc + 1;

    // Under the word being typed.
    const indent = @min(screen.col -| cells(s.word()) -| 3, screen.cols - 1 - width);
    var box: Box = .{ .rows = rows, .name = name, .desc = desc, .gap = gap, .indent = indent, .bar_from = 1, .bar_to = 0 };
    if (n > rows) {
        const size = @max(1, rows * rows / n);
        box.bar_from = s.top * (rows - size) / (n - rows);
        box.bar_to = box.bar_from + size - 1;
    }
    return box;
}

fn drawRow(w: *Writer, s: *const State, theme: *const Theme, box: Box, i: usize) Writer.Error!void {
    const row = s.rows[s.top + i];
    const picked = s.sel == s.top + i + 1;
    const fg = if (picked) theme.sel_fg else theme.fg;

    try w.writeAll("\r\n");
    if (box.indent > 0) try w.print("\x1b[{d}C", .{box.indent});
    try (if (picked) theme.sel_bg else theme.bg).write(w, 48);
    if (picked) try theme.match.write(w, 38);
    try w.writeAll(if (picked) "▌" else " ");
    const pic, const pic_color = icon(row.kind);
    try (Color{ .table = pic_color }).write(w, 38);
    try w.writeAll(pic);
    try w.writeAll(" ");

    const mark = @min(typedPart(s, row.kind, row.label), row.label.len);
    if (mark > 0) {
        try w.writeAll("\x1b[1m");
        try theme.match.write(w, 38);
    } else try fg.write(w, 38);
    try w.splatByteAll(' ', box.name -| try writeCut(w, row.label, box.name, mark, fg));

    try (if (picked) theme.sel_fg else theme.dim).write(w, 38);
    if (box.desc > 0) {
        try w.splatByteAll(' ', box.gap);
        try w.splatByteAll(' ', box.desc -| try writeCut(w, row.desc, box.desc, 0, .none));
    }
    try w.writeAll(if (i >= box.bar_from and i <= box.bar_to) "▐" else " ");
    try w.writeAll("\x1b[0m");
}

/// How many bytes of the name are already typed.
fn typedPart(s: *const State, kind: u8, label: []const u8) usize {
    const word = s.word();
    if (word.len > 0 and std.mem.startsWith(u8, label, word)) return word.len;
    const tail = if (std.mem.lastIndexOfScalar(u8, word, '/')) |at| word[at + 1 ..] else word;
    if (tail.len > 0 and std.ascii.startsWithIgnoreCase(label, tail)) return tail.len;
    if (kind == 'h' and std.mem.startsWith(u8, label, s.line())) return s.line_len;
    return 0;
}

test "nothing from the socket can drive the terminal" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    s.typed("x");
    try testing.expect(try state.testAnswer(s, "\x1b[31mred\\n\x07two\thistory\tp\t0\tF\x02a\x1bb\x02l\x1b]0;x\x07\x02d\x9b1"));
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try draw(&w, s, &.{}, .{ .cols = 80, .lines = 24, .col = 3, .used = 1 });
    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "\x1b[31m") == null);
    try testing.expect(std.mem.indexOfAny(u8, out, "\x07\x9b") == null);
    try testing.expect(std.mem.indexOf(u8, out, "\x1b]") == null);
    try testing.expect(std.mem.indexOf(u8, out, "red↵two") != null);
}

test "any bytes from the socket, any line and any screen are safe" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    var random_state: std.Random.DefaultPrng = .init(7);
    const random = random_state.random();
    const parts = [_][]const u8{ "\t", "\x02", "\\", "\\t", "\\n", "s", "a", "p", "j", "2", "99999999999999999999", "é", "日本", "\xe6", "\xff", "/", " ", "ch", "git ", "\x1b", "" };
    var line: [state.max_line]u8 = undefined;
    var msg: [4096]u8 = undefined;
    const draw_buf = try testing.allocator.alloc(u8, 128 * 1024);
    defer testing.allocator.free(draw_buf);
    for (0..20_000) |_| {
        switch (random.uintLessThan(u8, 8)) {
            0, 1, 2 => {
                // Add letters, delete some, or use another line.
                var len = if (random.boolean()) s.line_len else random.uintAtMost(usize, s.line_len);
                @memcpy(line[0..len], s.line()[0..len]);
                for (0..random.uintLessThan(usize, 4)) |_| {
                    const part = parts[random.uintLessThan(usize, parts.len)];
                    if (len + part.len > line.len) break;
                    @memcpy(line[len..][0..part.len], part);
                    len += part.len;
                }
                if (!s.isFor(line[0..len])) s.typed(line[0..len]);
            },
            3, 4 => {
                var w: std.Io.Writer = .fixed(&msg);
                try w.print("{s}\t{d}\t", .{ if (random.boolean()) "s" else "a", s.seq });
                if (random.boolean()) try w.print("x\thistory\tp\t{d}\t", .{random.uintAtMost(usize, s.line_len + 1)});
                for (0..random.uintLessThan(usize, 200)) |_| try w.writeAll(parts[random.uintLessThan(usize, parts.len)]);
                _ = s.answer(w.buffered());
            },
            5 => s.down(),
            6 => _ = if (random.boolean()) s.takeRow() else s.takeWord(),
            else => if (random.uintLessThan(u8, 9) == 0) s.newPrompt() else {
                _ = s.up();
            },
        }
        var w: std.Io.Writer = .fixed(draw_buf);
        const screen: Screen = .{
            .cols = random.uintAtMost(usize, 120) + 1,
            .lines = random.uintAtMost(usize, 40) + 1,
            .col = random.uintAtMost(usize, 130),
            .used = random.uintAtMost(usize, 50),
        };
        try draw(&w, s, &.{ .rows = random.uintAtMost(usize, 20) }, screen);
        try testing.expect(std.unicode.utf8ValidateSlice(w.buffered()));
        try testing.expect(s.tok <= s.line_len);
    }
}

test "every row of the box is as wide as the others" {
    const s = try testing.allocator.create(State);
    defer testing.allocator.destroy(s);
    s.* = .{};
    s.typed("ls ");
    try testing.expect(try state.testAnswer(s, "\t\tp\t0\tF\x02short\x02\x02file\tF\x02" ++ "a-very-long-name-that-is-wider-than-the-column-can-ever-be-in-the-box" ++ "\x02\x02a long text that does not fit in a small window"));
    var buf: [8192]u8 = undefined;
    for (1..100) |cols| {
        s.min_name = 0;
        s.min_desc = 0;
        var w: std.Io.Writer = .fixed(&buf);
        try draw(&w, s, &.{}, .{ .cols = cols, .lines = 24, .col = 5 % cols, .used = 1 });
        var rows = std.mem.splitSequence(u8, w.buffered(), "\r\n");
        _ = rows.first();
        var width: ?usize = null;
        while (rows.next()) |row| {
            // Without the colors. The indent is a cursor move, so it isn't counted.
            var plain: [2048]u8 = undefined;
            var n: usize = 0;
            var i: usize = 0;
            const end = std.mem.indexOf(u8, row, "\x1b[0m").?;
            while (i < end) {
                if (row[i] == 0x1b) {
                    while (!std.ascii.isAlphabetic(row[i])) i += 1;
                } else {
                    plain[n] = row[i];
                    n += 1;
                }
                i += 1;
            }
            const got = cells(plain[0..n]);
            try testing.expect(got < cols);
            if (width) |first| try testing.expectEqual(first, got) else width = got;
        }
    }
}

test "colors are written like in zsh" {
    try testing.expectEqual(Color{ .table = 236 }, Color.parse("236"));
    try testing.expectEqual(Color{ .table = 1 }, Color.parse("red"));
    try testing.expectEqual(Color{ .rgb = .{ 255, 136, 0 } }, Color.parse("#ff8800"));
    try testing.expectEqual(Color.none, Color.parse("what"));
    const look: Look = .parse("fg=244,underline");
    try testing.expectEqual(Color{ .table = 244 }, look.fg);
    try testing.expect(look.underline and !look.bold);
}
