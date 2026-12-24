//! Line protocol between the shell and the daemon.
//! One message is one line. Fields are split by a tab.
//! Inside a field: "\\" is a backslash, "\t" a tab, "\n" a newline.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sanitize = @import("sanitize.zig");

pub const max_fields = 8;
pub const max_line = 64 * 1024;

/// Add `s` to `out` as one safe field.
/// Control bytes are dropped, so model output can not send escape codes to the terminal.
pub fn escape(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(gpa, s.len + 8);
    const start = out.items.len;
    for (s) |c| {
        switch (c) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            // Kept as markers for now. They become "\t" and "\n" below.
            '\t', '\n' => try out.append(gpa, c),
            0...8, 11...31, 127 => {},
            else => try out.append(gpa, c),
        }
    }
    // Drop the multi-byte controls too, then write tabs and newlines as text.
    const cleaned = sanitize.inPlace(out.items[start..]);
    out.items.len = start + cleaned.len;
    var i = start;
    while (i < out.items.len) : (i += 1) {
        const c = out.items[i];
        if (c == '\t' or c == '\n') {
            out.items[i] = '\\';
            try out.insert(gpa, i + 1, if (c == '\t') 't' else 'n');
            i += 1;
        }
    }
}

/// Turn one field back into the real text. Caller frees.
pub fn unescape(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len) {
            i += 1;
            switch (s[i]) {
                't' => out.appendAssumeCapacity('\t'),
                'n' => out.appendAssumeCapacity('\n'),
                '\\' => out.appendAssumeCapacity('\\'),
                else => |other| {
                    // Unknown escape: keep it as it is.
                    out.appendAssumeCapacity('\\');
                    out.appendAssumeCapacity(other);
                },
            }
        } else {
            out.appendAssumeCapacity(c);
        }
    }
    return out.toOwnedSlice(gpa);
}

pub const Fields = struct {
    items: [max_fields][]const u8 = undefined,
    len: usize = 0,

    pub fn get(self: *const Fields, i: usize) []const u8 {
        return if (i < self.len) self.items[i] else "";
    }
};

/// Split a line on tabs. Extra fields after the last slot stay in the last one.
pub fn split(line: []const u8) Fields {
    var f: Fields = .{};
    var rest = line;
    while (f.len < max_fields - 1) {
        const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse break;
        f.items[f.len] = rest[0..tab];
        f.len += 1;
        rest = rest[tab + 1 ..];
    }
    f.items[f.len] = rest;
    f.len += 1;
    return f;
}

test "escape and unescape round trip" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const text = "echo \"a\tb\" \\\nnext line";
    try escape(gpa, &out, text);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.items, '\t') == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.items, '\n') == null);
    const back = try unescape(gpa, out.items);
    defer gpa.free(back);
    try std.testing.expectEqualStrings(text, back);
}

test "escape drops control bytes" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try escape(gpa, &out, "ls\x1b[31m -la\x07\r");
    try std.testing.expectEqualStrings("ls[31m -la", out.items);
}

test "escape drops 8-bit controls and direction marks" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, "s\t1\t");
    try escape(gpa, &out, "a\xc2\x9bb\xe2\x80\xaec\td");
    try std.testing.expectEqualStrings("s\t1\tabc\\td", out.items);
}

test "split keeps empty fields" {
    const f = split("s\t7\t\tgit st");
    try std.testing.expectEqual(@as(usize, 4), f.len);
    try std.testing.expectEqualStrings("s", f.get(0));
    try std.testing.expectEqualStrings("7", f.get(1));
    try std.testing.expectEqualStrings("", f.get(2));
    try std.testing.expectEqualStrings("git st", f.get(3));
    try std.testing.expectEqualStrings("", f.get(6));
}

test "unescape handles a trailing backslash" {
    const gpa = std.testing.allocator;
    const back = try unescape(gpa, "abc\\");
    defer gpa.free(back);
    try std.testing.expectEqualStrings("abc\\", back);
}

test "fuzz unescape and split" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var buf: [256]u8 = undefined;
    const n = smith.valueRangeAtMost(u16, 0, buf.len);
    smith.bytes(buf[0..n]);
    const input = buf[0..n];

    const f = split(input);
    try std.testing.expect(f.len >= 1 and f.len <= max_fields);

    var esc: std.ArrayList(u8) = .empty;
    defer esc.deinit(gpa);
    try escape(gpa, &esc, input);
    const back = try unescape(gpa, esc.items);
    defer gpa.free(back);
    try std.testing.expect(back.len <= input.len);
}
