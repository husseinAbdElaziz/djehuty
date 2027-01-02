//! The file with what we learned about one tool.
//! Rows: "s", path, name, description. And: "f", path, "1" if it takes a value, names, description.
//! The path is the sub-commands before it, like "remote add".

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const help_text = @import("help_text.zig");
const clean = help_text.clean;
const Help = help_text.Help;
const isFlag = help_text.isFlag;
const isName = help_text.isName;
const menu = @import("../../menu.zig");
const shell_words = @import("../../shell_words.zig");
const specs = @import("../../specs.zig");
const wire = @import("../../wire.zig");

/// A row that says: the top rows of this file come from the man page.
/// The help of the tool replaces them, and takes this row away.
pub const from_man = "m";
/// More sub-commands than we ever learn for one row.
const max_depth = 4;

pub fn hasRows(text: []const u8, path: []const u8) bool {
    var found = false;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (path.len == 0 and std.mem.eql(u8, line, from_man)) return false;
        const f = wire.split(line);
        if (f.get(0).len == 1 and std.mem.eql(u8, f.get(1), path)) found = true;
    }
    return found;
}

/// The file text with the rows of `path` replaced by `help`.
pub fn merge(arena: Allocator, old: []const u8, path: []const u8, help: Help) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, old, '\n');
    while (lines.next()) |line| {
        const f = wire.split(line);
        if (std.mem.eql(u8, f.get(1), path)) continue;
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    for (help.subs) |s| {
        try out.print(arena, "s\t{s}\t{s}\t{s}\n", .{ path, s.name, s.desc });
    }
    for (help.flags) |f| {
        try out.print(arena, "f\t{s}\t{d}\t", .{ path, @intFromBool(f.takes_arg) });
        for (f.names, 0..) |name, i| {
            if (i > 0) try out.append(arena, ' ');
            try out.appendSlice(arena, name);
        }
        try out.print(arena, "\t{s}\n", .{f.desc});
    }
    return out.items;
}

const Node = struct {
    name: []const u8,
    desc: []const u8 = "",
    subs: std.ArrayList(*Node) = .empty,
    opts: std.ArrayList(specs.Opt) = .empty,

    fn child(self: *Node, arena: Allocator, name: []const u8) Allocator.Error!*Node {
        for (self.subs.items) |sub| {
            if (std.mem.eql(u8, sub.name, name)) return sub;
        }
        const new = try arena.create(Node);
        new.* = .{ .name = name };
        try self.subs.append(arena, new);
        return new;
    }

    fn cmd(self: *const Node, arena: Allocator) Allocator.Error!specs.Cmd {
        const subs = try arena.alloc(specs.Cmd, self.subs.items.len);
        for (self.subs.items, subs) |sub, *out| out.* = try sub.cmd(arena);
        return .{ .name = self.name, .desc = self.desc, .subs = subs, .opts = self.opts.items };
    }
};

/// Builds the spec from the file text. Null when it has nothing we can use.
/// Every name is checked again, because it goes on the command line.
pub fn load(arena: Allocator, tool: []const u8, text: []const u8) Allocator.Error!?specs.Cmd {
    var root: Node = .{ .name = tool };
    var rows: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    row: while (lines.next()) |line| {
        const f = wire.split(line);
        const is_sub = std.mem.eql(u8, f.get(0), "s");
        if (!is_sub and !std.mem.eql(u8, f.get(0), "f")) continue;
        // Check the whole path first, so a broken row adds nothing.
        var path = std.mem.tokenizeScalar(u8, f.get(1), ' ');
        var depth: usize = 0;
        while (path.next()) |name| : (depth += 1) {
            if (depth == max_depth or !isName(name)) continue :row;
        }
        path.reset();
        var node = &root;
        while (path.next()) |name| node = try node.child(arena, name);
        if (is_sub) {
            if (!isName(f.get(2))) continue;
            const sub = try node.child(arena, f.get(2));
            if (f.get(3).len > 0) sub.desc = try clean(arena, f.get(3));
        } else if (std.mem.eql(u8, f.get(0), "f")) {
            var names: std.ArrayList([]const u8) = .empty;
            var all = std.mem.tokenizeScalar(u8, f.get(3), ' ');
            while (all.next()) |name| {
                if (isFlag(name) and shell_words.isSafe(name)) try names.append(arena, name);
            }
            if (names.items.len == 0) continue;
            try node.opts.append(arena, .{ .names = names.items, .desc = try clean(arena, f.get(4)), .takes_arg = std.mem.eql(u8, f.get(2), "1") });
        }
        rows += 1;
    }
    if (rows == 0) return null;
    return try root.cmd(arena);
}

test "a help we already read is not run again" {
    try testing.expect(!hasRows("", ""));
    try testing.expect(hasRows("s\t\tadd\tAdd one\n", ""));
    try testing.expect(!hasRows("s\t\tadd\tAdd one\n", "add"));
    try testing.expect(hasRows("f\tadd\t0\t--force\t\n", "add"));
    // Rows from the man page don't count for the top, because the help is better.
    try testing.expect(!hasRows("f\t\t0\t--force\t\nm\n", ""));
    try testing.expect(hasRows("f\t\t0\t--force\t\nm\nf\tadd\t0\t-x\t\n", "add"));
}

test "a row with a very deep path is skipped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "s\ta b c d e\tdeep\t\ns\ta b\tok\t\nx\tnew kind\tzz\t\n";
    const spec = (try load(arena, "mytool", text)).?;
    // Only "a b ok" made it.
    try testing.expectEqual(@as(usize, 1), spec.subs.len);
    try testing.expectEqual(@as(usize, 1), spec.subs[0].subs.len);
    try testing.expectEqualStrings("ok", spec.subs[0].subs[0].subs[0].name);
    try testing.expectEqual(@as(usize, 0), spec.subs[0].subs[0].subs[0].subs.len);
}

test "what we learned goes to a file and comes back as a spec" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const top: Help = .{
        .subs = &.{ .{ .name = "add", .desc = "Add a box" }, .{ .name = "list" } },
        .flags = &.{.{ .names = &.{ "-c", "--config" }, .takes_arg = true, .desc = "Config file" }},
    };
    var text = try merge(arena, "", "", top);
    // The help of a sub-command comes later, and is added to the same file.
    text = try merge(arena, text, "add", .{ .flags = &.{.{ .names = &.{"--force"}, .desc = "Old one" }} });
    text = try merge(arena, text, "add", .{ .flags = &.{.{ .names = &.{"--force"}, .desc = "Replace it" }} });

    const cmd = (try load(arena, "mytool", text)).?;
    try testing.expectEqualStrings("mytool", cmd.name);
    try testing.expectEqual(@as(usize, 2), cmd.subs.len);
    try testing.expectEqualStrings("Add a box", cmd.subs[0].desc);
    try testing.expectEqual(@as(usize, 1), cmd.subs[0].opts.len);
    try testing.expectEqualStrings("Replace it", cmd.subs[0].opts[0].desc);
    try testing.expect(cmd.opts[0].takes_arg);
    try testing.expectEqualStrings("--config", cmd.opts[0].names[1]);

    // A name that the shell reads in a special way is never used.
    const bad = "s\t\t$(id)\tx\ns\t\tok\tfine\nf\t\t0\t--a;b -$x --good\tdesc\nf\t../x\t0\t--up\t\nnonsense\n";
    const safe = (try load(arena, "mytool", bad)).?;
    try testing.expectEqual(@as(usize, 1), safe.subs.len);
    try testing.expectEqualStrings("ok", safe.subs[0].name);
    try testing.expectEqual(@as(usize, 1), safe.opts.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"--good"}), safe.opts[0].names);
    try testing.expect(try load(arena, "mytool", "") == null);
}

test "a learned spec adds rows and takes nothing away" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = @import("../../platform.zig").plainSlashes(buf[0..try tmp.dir.realPath(testing.io, &buf)]);

    const text = try merge(arena, "", "", .{
        .subs = &.{.{ .name = "new", .desc = "Make one" }},
        .flags = &.{.{ .names = &.{"--force"}, .desc = "Replace it" }},
    });
    const list = [_]specs.Cmd{(try load(arena, "mytool", text)).?};
    const src: menu.Sources = .{ .io = testing.io, .cwd = root, .home = root, .spec_list = &list, .learned = true };

    var m = try menu.build(arena, src, "mytool n");
    try testing.expectEqual(@as(usize, 2), m.items.len);
    try testing.expectEqualStrings("new", m.items[0].text);
    try testing.expectEqualStrings("Make one", m.items[0].desc);
    // A file still fits, and so do the words from the history.
    try testing.expectEqualStrings("notes.txt", m.items[1].text);
    try testing.expect(m.open and !m.exact);

    m = try menu.build(arena, src, "mytool --f");
    try testing.expectEqualStrings("--force", m.items[0].text);
    // The help text can miss a flag, so the flags you typed before stay.
    try testing.expect(m.open);

    // A tool that works on files still shows them after a space.
    const cat = [_]specs.Cmd{(try load(arena, "cat", text)).?};
    m = try menu.build(arena, .{ .io = testing.io, .cwd = root, .home = root, .spec_list = &cat, .learned = true }, "cat ");
    try testing.expectEqualStrings("notes.txt", m.items[m.items.len - 1].text);
}
