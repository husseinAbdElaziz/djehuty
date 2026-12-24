//! Change one key in the config text and keep the rest as the user wrote it,
//! comments included.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("../config.zig");

/// Write a value the way the file wants it: bare for numbers and booleans, quoted for text.
fn formatValue(gpa: Allocator, out: *std.ArrayList(u8), value: []const u8) Allocator.Error!void {
    const is_int = if (std.fmt.parseInt(i64, value, 10)) |_| true else |_| false;
    const bare = is_int or std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false");
    if (bare) {
        try out.appendSlice(gpa, value);
        return;
    }
    try out.append(gpa, '"');
    for (value) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}

/// Split "providers.x.model" into section "providers.x" and key "model".
fn splitKey(dotted: []const u8) struct { section: []const u8, key: []const u8 } {
    if (std.mem.lastIndexOfScalar(u8, dotted, '.')) |i| {
        return .{ .section = dotted[0..i], .key = dotted[i + 1 ..] };
    }
    return .{ .section = "", .key = dotted };
}

fn sectionName(line: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, config.stripComment(line), " \t\r");
    if (t.len >= 2 and t[0] == '[' and t[t.len - 1] == ']') {
        return std.mem.trim(u8, t[1 .. t.len - 1], " \t");
    }
    return null;
}

fn lineKey(line: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, config.stripComment(line), " \t\r");
    if (t.len == 0 or t[0] == '[') return null;
    const eq = std.mem.indexOfScalar(u8, t, '=') orelse return null;
    return std.mem.trim(u8, t[0..eq], " \t");
}

/// Read the raw value of a key, without quotes. Null when it is not set.
pub fn getValue(arena: Allocator, text: []const u8, dotted: []const u8) Allocator.Error!?[]const u8 {
    const want = splitKey(dotted);
    var current: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (sectionName(line)) |s| {
            current = s;
            continue;
        }
        if (!std.mem.eql(u8, current, want.section)) continue;
        const k = lineKey(line) orelse continue;
        if (!std.mem.eql(u8, k, want.key)) continue;
        const t = std.mem.trim(u8, config.stripComment(line), " \t\r");
        const raw = std.mem.trim(u8, t[std.mem.indexOfScalar(u8, t, '=').? + 1 ..], " \t");
        const v = config.parseValue(arena, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadValue => return raw,
        };
        return switch (v) {
            .string => |s| s,
            else => raw,
        };
    }
    return null;
}

/// Return new config text with one key changed. Comments and order are kept.
pub fn setValue(gpa: Allocator, text: []const u8, dotted: []const u8, value: []const u8) Allocator.Error![]u8 {
    const want = splitKey(dotted);

    var new_line: std.ArrayList(u8) = .empty;
    defer new_line.deinit(gpa);
    try new_line.appendSlice(gpa, want.key);
    try new_line.appendSlice(gpa, " = ");
    try formatValue(gpa, &new_line, value);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    // First pass: find where the line goes.
    var current: []const u8 = "";
    var in_section = want.section.len == 0;
    var section_found = in_section;
    var replace_at: ?usize = null; // line index to replace
    var insert_after: ?usize = null; // last useful line of the section
    var idx: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| : (idx += 1) {
        if (sectionName(line)) |s| {
            current = s;
            in_section = std.mem.eql(u8, current, want.section);
            if (in_section) {
                section_found = true;
                insert_after = idx;
            }
            continue;
        }
        if (!in_section) continue;
        if (lineKey(line)) |k| {
            insert_after = idx;
            if (std.mem.eql(u8, k, want.key) and replace_at == null) replace_at = idx;
        }
    }

    // Second pass: write.
    idx = 0;
    var wrote = false;
    it = std.mem.splitScalar(u8, text, '\n');
    const top_no_keys = want.section.len == 0 and insert_after == null and replace_at == null;
    if (top_no_keys) {
        try out.appendSlice(gpa, new_line.items);
        try out.append(gpa, '\n');
        wrote = true;
    }
    var first = true;
    while (it.next()) |line| : (idx += 1) {
        if (!first) try out.append(gpa, '\n');
        first = false;
        if (replace_at != null and replace_at.? == idx) {
            try out.appendSlice(gpa, new_line.items);
            wrote = true;
            continue;
        }
        try out.appendSlice(gpa, line);
        if (!wrote and replace_at == null and insert_after != null and insert_after.? == idx) {
            try out.append(gpa, '\n');
            try out.appendSlice(gpa, new_line.items);
            wrote = true;
        }
    }
    if (!wrote) {
        // The section does not exist yet.
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
        if (!section_found) {
            try out.append(gpa, '\n');
            try out.append(gpa, '[');
            try out.appendSlice(gpa, want.section);
            try out.appendSlice(gpa, "]\n");
        }
        try out.appendSlice(gpa, new_line.items);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}
