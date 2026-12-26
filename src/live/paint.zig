//! Draws the grey text after the cursor and the list under it.
//! The same look as `_dj_render` in shell/djehuty.zsh.
//!
//! One row:   ▌▸ src/        folder ▐
//!            | |  |           |     +- scroll bar
//!            | |  name        description
//!            | icon
//!            mark of the picked row

const std = @import("std");
const Writer = std.Io.Writer;
const State = @import("state.zig").State;

/// The C library knows how wide a letter is. bash asks it too, so both agree.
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

    /// `layer` is 38 for letters and 48 for what is behind them.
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

/// One letter of a text and how many cells it takes.
const Letters = struct {
    text: []const u8,
    at: usize = 0,

    const Letter = struct { bytes: []const u8, cells: usize };

    fn next(self: *Letters) ?Letter {
        if (self.at >= self.text.len) return null;
        const c = self.text[self.at];
        // Half a letter, or a byte that is no letter at all.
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
        // Less than 0: the C library does not know it.
        return .{ .bytes = bytes, .cells = if (width < 0) 1 else @intCast(width) };
    }
};

pub fn cells(text: []const u8) usize {
    var n: usize = 0;
    var it: Letters = .{ .text = text };
    while (it.next()) |letter| n += letter.cells;
    return n;
}

/// Write `text` in at most `width` cells, with "…" when it is cut. Returns the cells used.
/// The color changes from `first` to `rest` after `mark` bytes.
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

/// Everything after the cursor is ours. Take it off the screen.
pub const wipe = "\x1b[J";

/// Draw the grey text and the list. The cursor ends where it was.
pub fn draw(w: *Writer, s: *State, theme: *const Theme, screen: Screen) Writer.Error!void {
    // ?2026: the terminal shows all of it at once. One that does not know it does nothing.
    try w.writeAll("\x1b[?2026h" ++ wipe);
    const box = layout(s, theme, screen);
    if (box) |b| {
        // Make room first. On the last line of the screen this moves everything up.
        for (0..b.rows) |_| try w.writeAll("\x1bD");
        try w.print("\x1b[{d}A", .{b.rows});
    }
    // Save the cursor, and no line wrap: a wrong width can not break the lines under it.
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

/// Where the box goes and how big it is. Null when it does not fit.
fn layout(s: *State, theme: *const Theme, screen: Screen) ?Box {
    const n = s.n_rows;
    const rows = @min(n, theme.rows, screen.lines -| @max(3, screen.used + 1));
    if (rows == 0) return null;
    if (s.sel > 0 and s.sel - 1 < s.top) s.top = s.sel - 1;
    if (s.sel > s.top + rows) s.top = s.sel - rows;
    s.top = @min(s.top, n - rows);

    // The columns only grow while one word is typed, so the box does not jump.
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

    // The part that is already typed has its own color.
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

/// How many bytes of the name the user typed already.
fn typedPart(s: *const State, kind: u8, label: []const u8) usize {
    const word = s.word();
    if (word.len > 0 and std.mem.startsWith(u8, label, word)) return word.len;
    const tail = if (std.mem.lastIndexOfScalar(u8, word, '/')) |at| word[at + 1 ..] else word;
    if (tail.len > 0 and std.ascii.startsWithIgnoreCase(label, tail)) return tail.len;
    if (kind == 'h' and std.mem.startsWith(u8, label, s.line())) return s.line_len;
    return 0;
}
