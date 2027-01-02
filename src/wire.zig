//! Line protocol between the shell and the daemon.
//! One message per line, with tabs between the fields.
//! Inside a field: "\\" is a backslash, "\t" a tab, "\n" a newline.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const sanitize = @import("sanitize.zig");

const max_fields = 8;
pub const max_line = 64 * 1024;
/// Separates the parts of a menu row. `escape` drops this byte, so no part can have it.
pub const row_sep = 0x02;

/// Adds `s` to `out` as one safe field.
/// Control bytes are dropped, so model output can't send escape codes to the terminal.
pub fn escape(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    const start = out.items.len;
    try out.appendSlice(gpa, s);
    const kept = sanitize.inPlace(out.items[start..]).len;
    out.items.len = start + kept;
    var extra: usize = 0;
    for (out.items[start..]) |c| extra += @intFromBool(isSpecial(c));
    if (extra == 0) return;
    _ = try out.addManyAsSlice(gpa, extra);
    // Fill from the end, so each byte moves only once.
    const text = out.items;
    var from = start + kept;
    var to = text.len;
    while (from > start) {
        from -= 1;
        const c = text[from];
        to -= 1;
        text[to] = switch (c) {
            '\t' => 't',
            '\n' => 'n',
            else => c,
        };
        if (!isSpecial(c)) continue;
        to -= 1;
        text[to] = '\\';
    }
}

/// A byte that is written as two inside a field.
fn isSpecial(c: u8) bool {
    return c == '\\' or c == '\t' or c == '\n';
}

/// Adds a tab, then `s` as the next field.
pub fn field(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(gpa, '\t');
    try escape(gpa, out, s);
}

/// Turns one field back into the real text. Caller frees.
pub fn unescape(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    // Exactly this much, so a fixed buffer of the same size is enough.
    try out.ensureTotalCapacityPrecise(gpa, s.len);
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

/// True when `rest` holds a complete "suggest" line.
/// `rest` is what the shell sent after the line the daemon is looking at.
pub fn suggestWaits(rest: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rest, from, '\n')) |nl| {
        if (std.mem.startsWith(u8, rest[from..nl], "s\t")) return true;
        from = nl + 1;
    }
    return false;
}

pub const Fields = struct {
    items: [max_fields][]const u8 = undefined,
    len: usize = 0,

    pub fn get(self: *const Fields, i: usize) []const u8 {
        return if (i < self.len) self.items[i] else "";
    }
};

/// Splits a line on tabs. With too many fields, the last one gets the rest.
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

test "a newer suggest line that already waits" {
    try testing.expect(suggestWaits("s\t2\t/tmp\tgit st\n"));
    try testing.expect(suggestWaits("x\t0\t/tmp\tls\ns\t3\t/tmp\tgi\nx"));
    // Not complete yet, or not a suggest line.
    try testing.expect(!suggestWaits("s\t2\t/tmp\tgit"));
    try testing.expect(!suggestWaits("x\t0\t/tmp\tls\nstat\n"));
    try testing.expect(!suggestWaits(""));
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
