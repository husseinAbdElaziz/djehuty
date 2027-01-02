//! Changes one key in the config text and keeps the rest as it was, comments too.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const config = @import("../config.zig");
const line_mod = @import("line.zig");
const Line = line_mod.Line;

/// True when the value is safe to write without quotes.
fn isPlain(value: []const u8) bool {
    if (value.len == 0 or value[value.len - 1] == ':') return false;
    if (!std.ascii.isAlphanumeric(value[0])) return false;
    for (value) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "._/:+-", c) != null)) return false;
    }
    return true;
}

/// Adds quotes only when needed.
fn formatValue(gpa: Allocator, out: *std.ArrayList(u8), value: []const u8) Allocator.Error!void {
    if (isPlain(value)) {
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

fn keyLine(gpa: Allocator, indent: usize, key: []const u8, value: ?[]const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(gpa, ' ', indent);
    try out.appendSlice(gpa, key);
    try out.append(gpa, ':');
    if (value) |v| {
        try out.append(gpa, ' ');
        try formatValue(gpa, &out, v);
    }
    return out.items;
}

/// The file as lines, and "providers.x.model" as its parts.
const Doc = struct {
    lines: std.ArrayList([]const u8) = .empty,
    /// Same length as `lines`. Null for empty lines, comments and lines we can't read.
    parsed: std.ArrayList(?Line) = .empty,
    parts: std.ArrayList([]const u8) = .empty,

    fn init(arena: Allocator, text: []const u8, dotted: []const u8) Allocator.Error!Doc {
        var doc: Doc = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            try doc.lines.append(arena, line);
            try doc.parsed.append(arena, line_mod.splitLine(line) catch null);
        }
        var parts = std.mem.splitScalar(u8, dotted, '.');
        while (parts.next()) |part| try doc.parts.append(arena, part);
        return doc;
    }
};

const Found = struct {
    /// How many parts of the key are in the file.
    matched: usize,
    /// Line of the last part that is in the file.
    at: usize = 0,
    /// Where the first missing part goes, and how far to indent it.
    insert_at: usize = 0,
    indent: usize = 0,
};

/// Walks down the file, one part of the key at a time.
/// When a key is there twice it takes the last one, like the parser.
fn locate(lines: []const ?Line, parts: []const []const u8) Found {
    var lo: usize = 0;
    var hi: usize = lines.len;
    var indent: usize = 0;
    var at: usize = 0;
    for (parts, 0..) |part, depth| {
        var hit: ?usize = null;
        var last: ?usize = null;
        for (lines[lo..hi], lo..) |maybe, i| {
            const line = maybe orelse continue;
            last = i;
            if (line.indent == indent and std.mem.eql(u8, line.key, part)) hit = i;
        }
        at = hit orelse return .{
            .matched = depth,
            .at = at,
            .insert_at = if (last) |i| i + 1 else lo,
            .indent = indent,
        };
        // The keys under this one: the next lines that are indented more.
        lo = at + 1;
        var end = lo;
        while (end < hi) : (end += 1) {
            if (lines[end]) |line| {
                if (line.indent <= indent) break;
            }
        }
        hi = end;
        indent += 2;
        for (lines[lo..hi]) |maybe| {
            if (maybe) |line| {
                indent = line.indent;
                break;
            }
        }
    }
    return .{ .matched = parts.len, .at = at };
}

/// Without quotes. Null when it's not set.
pub fn getValue(arena: Allocator, text: []const u8, dotted: []const u8) Allocator.Error!?[]const u8 {
    const doc = try Doc.init(arena, text, dotted);
    const found = locate(doc.parsed.items, doc.parts.items);
    if (found.matched != doc.parts.items.len) return null;
    const raw = doc.parsed.items[found.at].?.value;
    if (raw.len == 0) return null;
    const value = line_mod.parseScalar(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadValue => return raw,
    };
    return value.text;
}

pub fn setValue(gpa: Allocator, text: []const u8, dotted: []const u8, value: []const u8) Allocator.Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try Doc.init(arena, text, dotted);
    const lines = &doc.lines;
    const parts = doc.parts.items;
    const found = locate(doc.parsed.items, parts);

    if (found.matched == parts.len) {
        const old_line = lines.items[found.at];
        const old = doc.parsed.items[found.at].?;
        const new_line = try keyLine(arena, old.indent, parts[parts.len - 1], value);
        // Keep the user's comment after the old value.
        const after = old_line[@intFromPtr(old.value.ptr) - @intFromPtr(old_line.ptr) + old.value.len ..];
        const has_comment = std.mem.indexOfScalar(u8, after, '#') != null;
        // A "#" with no space in front of it would become part of the new value.
        const gap = if (has_comment and after[0] == '#') " " else "";
        lines.items[found.at] = if (has_comment) try std.mem.concat(arena, u8, &.{ new_line, gap, after }) else new_line;
    } else {
        var at = found.insert_at;
        if (found.matched == 0) {
            // Text that ends with a newline has an empty last line.
            const end = if (lines.items[lines.items.len - 1].len == 0) lines.items.len - 1 else lines.items.len;
            if (parts.len == 1) {
                // A single key goes above the first key or section.
                at = for (doc.parsed.items, 0..) |line, i| {
                    if (line != null) break i;
                } else end;
            } else {
                // A new section goes to the end, after an empty line.
                at = end;
                if (at > 0 and std.mem.trim(u8, lines.items[at - 1], " \t\r").len > 0) {
                    try lines.insert(arena, at, "");
                    at += 1;
                }
            }
        }
        var indent = found.indent;
        for (parts[found.matched..], found.matched..) |part, i| {
            const v = if (i == parts.len - 1) value else null;
            try lines.insert(arena, at, try keyLine(arena, indent, part, v));
            at += 1;
            indent += 2;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (lines.items, 0..) |line, i| {
        if (i > 0) try out.append(gpa, '\n');
        try out.appendSlice(gpa, line);
    }
    if (out.items.len == 0 or out.items[out.items.len - 1] != '\n') try out.append(gpa, '\n');
    return out.toOwnedSlice(gpa);
}

test "setValue replaces, inserts and appends" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Replace a top level key. The comment above it stays.
    const a = try setValue(gpa, config.default_text, "provider", "anthropic");
    defer gpa.free(a);
    try testing.expect(std.mem.indexOf(u8, a, "provider: anthropic\n") != null);
    try testing.expect(std.mem.indexOf(u8, a, "provider: apple") == null);
    try testing.expect(std.mem.indexOf(u8, a, "# Which provider answers") != null);

    // Replace inside a section, without adding quotes.
    const b = try setValue(gpa, a, "suggest.debounce_ms", "200");
    defer gpa.free(b);
    try testing.expectEqualStrings("200", (try getValue(arena, b, "suggest.debounce_ms")).?);

    // A comment after the value stays too.
    const noted = try setValue(gpa, "provider: apple  # my laptop\nsuggest:\n  ai: \"yes # no\" # why\n", "provider", "openai");
    defer gpa.free(noted);
    try testing.expectEqualStrings("provider: openai  # my laptop\nsuggest:\n  ai: \"yes # no\" # why\n", noted);
    const noted2 = try setValue(gpa, noted, "suggest.ai", "false");
    defer gpa.free(noted2);
    try testing.expectEqualStrings("provider: openai  # my laptop\nsuggest:\n  ai: false # why\n", noted2);

    // A comment that touches the old value must not end up inside the new one.
    const glued = try setValue(gpa, "provider: # todo\nsuggest:\n  ai: \"yes\"#x\n", "provider", "openai");
    defer gpa.free(glued);
    const glued2 = try setValue(gpa, glued, "suggest.ai", "false");
    defer gpa.free(glued2);
    try testing.expectEqualStrings("provider: openai # todo\nsuggest:\n  ai: false #x\n", glued2);
    try testing.expectEqualStrings("openai", (try getValue(arena, glued2, "provider")).?);

    const c = try setValue(gpa, b, "providers.anthropic.model", "claude-haiku-5-5");
    defer gpa.free(c);
    try testing.expectEqualStrings("claude-haiku-5-5", (try getValue(arena, c, "providers.anthropic.model")).?);

    const d = try setValue(gpa, c, "providers.anthropic.effort", "medium");
    defer gpa.free(d);

    var diag: config.Diag = .{};
    const cfg = try config.parse(arena, d, &diag);
    try testing.expectEqualStrings("anthropic", cfg.provider);
    try testing.expectEqual(@as(u32, 200), cfg.debounce_ms);
    try testing.expectEqualStrings("claude-haiku-5-5", cfg.active().?.model);
    try testing.expectEqualStrings("medium", cfg.active().?.effort);
}

test "setValue changes the line that the parser reads" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { text: []const u8, key: []const u8, value: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .text = "provider: apple\nprovider: none\n", .key = "provider", .value = "openai", .want = "provider: apple\nprovider: openai\n" },
        .{
            .text = "privacy:\n  redact: true\nprivacy:\n  redact: true\n",
            .key = "privacy.redact",
            .value = "false",
            .want = "privacy:\n  redact: true\nprivacy:\n  redact: false\n",
        },
        // Only the first section has the key, so it's added to the last.
        .{
            .text = "privacy:\n  redact: true\nprivacy:\n  project_notes: true\n",
            .key = "privacy.redact",
            .value = "false",
            .want = "privacy:\n  redact: true\nprivacy:\n  project_notes: true\n  redact: false\n",
        },
    }) |case| {
        const got = try setValue(gpa, case.text, case.key, case.value);
        defer gpa.free(got);
        try testing.expectEqualStrings(case.want, got);
        try testing.expectEqualStrings(case.value, (try getValue(arena, got, case.key)).?);
    }

    var diag: config.Diag = .{};
    const text = try setValue(arena, "provider: none\nprivacy:\n  redact: true\nprivacy:\n  redact: true\n", "privacy.redact", "false");
    try testing.expect(!(try config.parse(arena, text, &diag)).redact);
}

test "setValue on an empty file" {
    const gpa = testing.allocator;
    const a = try setValue(gpa, "", "provider", "openai");
    defer gpa.free(a);
    try testing.expectEqualStrings("provider: openai\n", a);
    const b = try setValue(gpa, "suggest:\n  ai: true\n", "provider", "openai");
    defer gpa.free(b);
    try testing.expectEqualStrings("provider: openai\nsuggest:\n  ai: true\n", b);
    // A new provider goes under the existing "providers", with the same indent.
    const c = try setValue(gpa, "providers:\n    a:\n        model: m\n# end\n", "providers.b.model", "it's \"x\"");
    defer gpa.free(c);
    try testing.expectEqualStrings("providers:\n    a:\n        model: m\n    b:\n      model: \"it's \\\"x\\\"\"\n# end\n", c);
}
