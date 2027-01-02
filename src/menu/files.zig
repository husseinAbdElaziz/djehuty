//! Files and folders.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const List = base.List;
const Sources = base.Sources;
const words = @import("../shell_words.zig");
const platform = @import("../platform.zig");
const Fixture = @import("fixture.zig").Fixture;
const expectTexts = @import("fixture.zig").expectTexts;

/// The shell expands "$HOME/x", "*.txt" and "$(...)", so we can't list them.
const expands = if (platform.is_windows) "$*?" else "$*?`";

pub fn addPaths(list: *List, src: Sources, partial: []const u8, folders_only: bool) Allocator.Error!void {
    const arena = list.arena;
    if (shellExpands(partial)) return;
    if (std.mem.eql(u8, partial, "~")) return;

    const slash = platform.findLastSlash(partial);
    const typed_dir = if (slash) |i| partial[0 .. i + 1] else "";
    const prefix = try words.unescape(arena, if (slash) |i| partial[i + 1 ..] else partial);
    const real_dir = try src.realPath(arena, typed_dir) orelse return;

    // The names come sorted, so we can stop at the first full list.
    const entries = src.list(arena, real_dir) orelse return;
    for (entries) |f| {
        if (list.full()) break;
        // Only show hidden files after a dot.
        if (f.name[0] == '.' and (prefix.len == 0 or prefix[0] != '.')) continue;
        if (!std.ascii.startsWithIgnoreCase(f.name, prefix)) continue;
        if (words.hasControl(f.name)) continue;
        if (folders_only and !f.is_dir) continue;
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, typed_dir);
        if (typed_dir.len == 0) try words.escapeHere(arena, &text, f.name) else try words.escape(arena, &text, f.name);
        if (f.is_dir) try text.append(arena, platform.slashFor(typed_dir));
        // Already typed in full.
        if (std.mem.eql(u8, text.items, partial)) {
            list.whole = true;
            continue;
        }
        const display = if (f.is_dir) try std.fmt.allocPrint(arena, "{s}/", .{f.name}) else f.name;
        try list.add(.{ .kind = if (f.is_dir) .folder else .file, .text = text.items, .display = display, .desc = if (f.is_dir) "folder" else "file" });
    }
}

/// True when the shell would change `word` before the tool sees it. "cost\$/" is a plain name.
fn shellExpands(word: []const u8) bool {
    for (word, 0..) |c, i| {
        if (std.mem.indexOfScalar(u8, expands, c) != null and !words.escaped(word, i)) return true;
    }
    return false;
}

test "a path with an escaped sign is a plain name" {
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("cost$/jan.csv", "x");
    try f.write("~/in-tilde.txt", "x");
    try f.write("in-home.txt", "x");
    try expectTexts(try f.menu("cat cost\\$/"), &.{"cost\\$/jan.csv"});
    try expectTexts(try f.menu("cat $HOME/"), &.{});
    // The test folder is also the home folder. "\~" is a folder with that name.
    try expectTexts(try f.menu("cat ~/in-h"), &.{"~/in-home.txt"});
    try expectTexts(try f.menu("cat \\~/"), &.{"\\~/in-tilde.txt"});
}

test "files and folders" {
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("src/main.zig", "x");
    try f.write("src/My File.txt", "x");
    try f.write("notes.md", "x");
    try f.write(".hidden", "x");

    try expectTexts(try f.menu("cat "), &.{ "notes.md", "src/" });
    // A file tool with a built-in spec shows them too.
    try expectTexts(try f.menu("node "), &.{ "notes.md", "src/" });
    try expectTexts(try f.menu("cat ."), &.{".hidden"});
    try expectTexts(try f.menu("cd "), &.{"src/"});
    const m = try f.menu("cat src/m");
    try expectTexts(m, &.{ "src/main.zig", "src/My\\ File.txt" });
    try testing.expectEqualStrings("main.zig", m.items[0].display);
    try testing.expectEqual(@as(usize, 5), m.token_len);
    // A name typed with a backslash still matches.
    try expectTexts(try f.menu("cat src/My\\ F"), &.{"src/My\\ File.txt"});
    try expectTexts(try f.menu("cat ~/no"), &.{"~/notes.md"});
    // Tools with sub-commands only show files for something that looks like a path.
    try expectTexts(try f.menu("git ./s"), &.{"./src/"});
    // No rows for text the shell expands.
    try expectTexts(try f.menu("cat $HOME/"), &.{});
}

test "a file name with a newline is never offered" {
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    // Accepting such a row would put a second command on the line.
    try f.write("evil\nrm -rf x", "x");
    try f.write("tab\there", "x");
    try f.write("fine.txt", "x");
    try expectTexts(try f.menu("cat "), &.{"fine.txt"});

    try f.write(".git/HEAD", "ref: refs/heads/main\n");
    f.git_status = "?? evil\nrm -rf x\x00?? fine.txt\x00";
    try expectTexts(try f.menu("git add "), &.{"fine.txt"});
}

test "a file name that looks like an option is offered as a file" {
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    // Without "./", rm would read "-rf" as an option, and vim would run "+cmd".
    try f.write("-rf", "x");
    try f.write("+cmd", "x");
    // zsh would turn "=ls" into the path of the ls program.
    try f.write("=ls", "x");
    try f.write("fine.txt", "x");
    try expectTexts(try f.menu("cat "), &.{ "./+cmd", "./-rf", "\\=ls", "fine.txt" });

    try f.write(".git/HEAD", "ref: refs/heads/main\n");
    f.git_status = "?? --output=notes.md\x00?? fine.txt\x00";
    try expectTexts(try f.menu("git add "), &.{ "./--output=notes.md", "fine.txt" });
}

test "files do not pop up where they make no sense" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("notes.md", "x");
    // A known tool, nothing typed yet.
    try expectTexts(try f.menu("git status "), &.{});
    // An unknown tool that isn't about files.
    try expectTexts(try f.menu("echo "), &.{});
    try expectTexts(try f.menu("echo n"), &.{"notes.md"});
    try expectTexts(try f.menu("cat "), &.{"notes.md"});
}
