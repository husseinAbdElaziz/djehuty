//! Program names and their flags.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const List = base.List;
const Sources = base.Sources;
const extends = base.extends;
const specs = @import("../specs.zig");
const words = @import("../shell_words.zig");
const platform = @import("../platform.zig");
const Fixture = @import("fixture.zig").Fixture;
const expectTexts = @import("fixture.zig").expectTexts;

/// Shell built-ins aren't files, so PATH doesn't list them.
const built_ins: []const []const u8 = if (platform.is_windows)
    &.{ "cd", "cls", "ls", "dir", "cat", "cp", "mv", "rm", "echo", "pwd", "history", "pushd", "popd", "exit" }
else
    &.{ "cd", "echo", "export", "source", "alias", "unset", "exit", "history", "which", "pushd", "popd", "type", "exec", "eval" };

/// The name you type for a program: "Code.cmd" is "code". Null when it isn't a program.
fn windowsName(arena: Allocator, file: []const u8) Allocator.Error!?[]const u8 {
    const ext = std.fs.path.extension(file);
    for (platform.program_endings) |known| {
        if (std.ascii.eqlIgnoreCase(ext, known)) return try std.ascii.allocLowerString(arena, file[0 .. file.len - ext.len]);
    }
    return null;
}

pub fn addCommands(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    // Tools with a spec go first, because they have a description.
    for (src.spec_list) |*c| {
        if (list.fits(c.name, partial))
            try list.add(.{ .kind = .command, .text = c.name, .desc = c.desc });
    }
    // The names are sorted, so start at the first match and stop at the first miss.
    var lo: usize = 0;
    var hi: usize = src.commands.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, src.commands[mid], partial) == .lt) lo = mid + 1 else hi = mid;
    }
    if (lo < src.commands.len and std.mem.eql(u8, src.commands[lo], partial)) list.whole = true;
    for (src.commands[lo..]) |name| {
        if (list.full()) break;
        if (!std.mem.startsWith(u8, name, partial)) break;
        // A copy, because the daemon reads PATH again and frees the old names.
        if (name.len > partial.len) try list.add(.{ .kind = .command, .text = try list.arena.dupe(u8, name) });
    }
}

/// The names of all programs in PATH. The daemon reads them again now and then.
pub const CommandIndex = struct {
    arena: ?std.heap.ArenaAllocator = null,
    names: []const []const u8 = &.{},

    pub fn deinit(self: *CommandIndex) void {
        if (self.arena) |a| a.deinit();
        self.* = .{};
    }

    /// Read PATH again, in place.
    pub fn load(self: *CommandIndex, gpa: Allocator, io: Io, path_env: []const u8) Allocator.Error!void {
        const fresh = try scan(gpa, io, path_env);
        self.deinit();
        self.* = fresh;
    }

    /// The slow part, because it reads every folder in PATH.
    pub fn scan(gpa: Allocator, io: Io, path_env: []const u8) Allocator.Error!CommandIndex {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(gpa);
        var names: std.ArrayList([]const u8) = .empty;

        for (built_ins) |b| {
            try seen.put(gpa, b, {});
            try names.append(arena, b);
        }

        var dirs = std.mem.tokenizeScalar(u8, path_env, std.fs.path.delimiter);
        while (dirs.next()) |dir_path| {
            // "." in PATH means the folder of the shell, not ours.
            if (if (platform.is_windows) !std.fs.path.isAbsolute(dir_path) else dir_path[0] != '/') continue;
            var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            var count: usize = 0;
            while (it.next(io) catch null) |entry| {
                count += 1;
                if (count > base.max_dir_entries) break;
                if (entry.kind == .directory or entry.name.len == 0 or entry.name[0] == '.') continue;
                // The name goes on the command line without escaping.
                if (!words.isSafe(entry.name)) continue;
                if (platform.is_windows) {
                    const program = try windowsName(arena, entry.name) orelse continue;
                    if (program.len == 0 or (try seen.getOrPut(gpa, program)).found_existing) continue;
                    try names.append(arena, program);
                    continue;
                }
                if (seen.contains(entry.name)) continue;
                const owned = try arena.dupe(u8, entry.name);
                try seen.put(gpa, owned, {});
                try names.append(arena, owned);
            }
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);

        return .{ .arena = arena_state, .names = names.items };
    }
};

pub fn addFlags(list: *List, cmd: *const specs.Cmd, partial: []const u8) Allocator.Error!void {
    for (cmd.opts) |*o| {
        // Prefer the long spelling: it explains itself.
        var pick: []const u8 = "";
        for (o.names) |n| {
            if (extends(n, partial) and n.len > pick.len) pick = n;
        }
        if (pick.len == 0) continue;
        const display = if (o.names.len > 1) try std.mem.join(list.arena, ", ", o.names) else "";
        try list.add(.{ .kind = .flag, .text = pick, .display = display, .desc = o.desc });
    }
}

test "command names: known tools first, then PATH" {
    var f = try Fixture.init();
    defer f.deinit();
    const m = try f.menu("g");
    try expectTexts(m, &.{ "git", "gawk", "gzip" });
    try testing.expectEqualStrings("Version control", m.items[0].desc);
    try testing.expectEqual(@as(usize, 1), m.token_len);
    try expectTexts(try f.menu("git"), &.{});
}

test "a row keeps its name when PATH is read again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var list: List = .{ .arena = arena_state.allocator() };
    var name = "gawk".*;
    try addCommands(&list, .{ .io = testing.io, .cwd = "", .home = "", .commands = &.{&name}, .spec_list = &.{} }, "ga");
    @memset(&name, 'x');
    try testing.expectEqualStrings("gawk", list.items.items[0].text);
}

test "sub-commands and flags" {
    var f = try Fixture.init();
    defer f.deinit();
    try expectTexts(try f.menu("git "), &.{ "status", "stash", "checkout", "push", "add", "commit" });
    try expectTexts(try f.menu("git st"), &.{ "status", "stash" });
    const m = try f.menu("git commit -");
    try expectTexts(m, &.{ "--message", "--amend" });
    try testing.expectEqualStrings("-m, --message", m.items[0].display);
    try testing.expectEqual(@as(usize, 1), m.token_len);
}

test "command index reads PATH" {
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("bin/zz-tool", "x");
    try f.write("bin/aa-tool", "x");
    try f.write("bin/odd name;x", "x");
    var index: CommandIndex = .{};
    defer index.deinit();
    const path = try std.fmt.allocPrint(f.arena(), "/nonexistent:{s}/bin", .{f.root});
    try index.load(testing.allocator, testing.io, path);
    try testing.expect(std.sort.isSorted([]const u8, index.names, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt));
    var saw: usize = 0;
    for (index.names) |n| {
        // Skip names the shell would split.
        try testing.expect(std.mem.indexOfAny(u8, n, " ;") == null);
        if (std.mem.eql(u8, n, "zz-tool") or std.mem.eql(u8, n, "aa-tool") or std.mem.eql(u8, n, "cd")) saw += 1;
    }
    try testing.expectEqual(@as(usize, 3), saw);
}
