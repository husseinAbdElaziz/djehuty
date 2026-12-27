//! Line protocol between the shell and the daemon.
//! One message per line, with tabs between the fields.
//! Inside a field: "\\" is a backslash, "\t" a tab, "\n" a newline.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sanitize = @import("sanitize.zig");

pub const max_fields = 8;
pub const max_line = 64 * 1024;

/// Adds `s` to `out` as one safe field.
/// Control bytes are dropped, so model output can't send escape codes to the terminal.
pub fn escape(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(gpa, s.len + 8);
    const start = out.items.len;
    for (s) |c| {
        switch (c) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            // Keep them for now, they become "\t" and "\n" below.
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

/// Adds a tab, then `s` as the next field.
pub fn field(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(gpa, '\t');
    try escape(gpa, out, s);
}

/// Turns one field back into the real text. Caller frees.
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
