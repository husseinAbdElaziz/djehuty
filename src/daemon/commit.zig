//! Commit messages from your changes.
//! While you type `git commit -m "`, a model reads what git is about to commit
//! and writes a subject, which becomes the grey text. `Config.seesChanges` says which model may.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const safe_git = @import("safe_git.zig");
const diff = @import("commit/diff.zig");
const line = @import("commit/line.zig");
const ready = @import("commit/ready.zig");
const subject = @import("commit/subject.zig");

pub const Spot = line.Spot;
pub const spotFor = line.spotFor;
pub const cutOldMessage = line.cutOldMessage;
pub const Size = diff.Size;
pub const Hide = diff.Hide;
pub const Ready = ready.Ready;
pub const keyOf = ready.keyOf;
pub const hasType = subject.hasType;
pub const subjectOf = subject.subjectOf;
pub const suffix = subject.suffix;

/// Don't read more than this from git.
const max_raw = 4 * 1024 * 1024;
/// A huge repo isn't worth waiting longer for.
const give_up: Io.Duration = .fromSeconds(3);

/// What git is about to commit around `cwd`, cut for the model.
/// Null when there's nothing to commit or git failed.
pub fn changes(arena: Allocator, gpa: Allocator, io: Io, cwd: []const u8, all: bool, size: Size, hide: Hide) Io.Cancelable!?[]const u8 {
    // The repo's settings can't start a diff tool or a text filter here.
    // safe_git.zig turns off the other ones.
    // Git's own names for the two sides, whatever the user's config says.
    const common = [_][]const u8{ "--no-color", "--no-ext-diff", "--no-textconv", safe_git.no_submodules, "-M", "--src-prefix=a/", "--dst-prefix=b/" };
    const what = if (all) "HEAD" else "--cached";
    const text = text: {
        if (try safe_git.run(gpa, io, cwd, &([_][]const u8{ "diff", what, "-U0", "-p" } ++ common), max_raw, give_up)) |raw| {
            defer gpa.free(raw);
            break :text diff.trim(arena, raw, size, hide) catch return null;
        }
        // Too much to read, so ask only for the names and the numbers.
        const raw = try safe_git.run(gpa, io, cwd, &([_][]const u8{ "diff", what, "--numstat" } ++ common), max_raw, give_up) orelse return null;
        defer gpa.free(raw);
        break :text diff.trimStat(arena, raw, size) catch return null;
    };
    return if (text.len == 0) null else text;
}

/// True when this project writes subjects like "fix: text".
pub fn projectUsesTypes(gpa: Allocator, io: Io, cwd: []const u8) Io.Cancelable!bool {
    const log = try safe_git.run(gpa, io, cwd, &.{ "log", "-n", "12", "--no-merges", "--format=%s" }, 16 * 1024, give_up) orelse return false;
    defer gpa.free(log);
    return subject.usesTypes(log);
}

test "odd input never breaks the scanner or the quotes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pieces = [_][]const u8{
        "git",     "commit", "-m", "-am", "--message", "--message=", "--amend", "--all",
        "\"",      "'",      "\\", " ",   " ",         ";",          "&&",      "|",
        "fix: ",   "$",      "`",  "\n",  "-",         "!",
        "é",
        "\x1b[1m",
    };
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    for (0..20_000) |_| {
        _ = arena_state.reset(.retain_capacity);
        var typed: std.ArrayList(u8) = .empty;
        for (0..random.uintLessThan(usize, 14)) |_| {
            try typed.appendSlice(arena, pieces[random.uintLessThan(usize, pieces.len)]);
        }

        // The message is always inside the line.
        if (line.find(typed.items)) |spot| try testing.expect(spot.typed_len < typed.items.len);

        // Wherever we split the line, the grey text can only get shorter.
        const at = random.uintAtMost(usize, typed.items.len);
        const ghost = typed.items[at..];
        const kept = (try cutOldMessage(arena, typed.items[0..at], ghost)).ghost;
        try testing.expect(std.mem.startsWith(u8, ghost, kept));

        // The same text as a model answer has to stay inside the quotes.
        const quote: u8 = ([_]u8{ 0, '"', '\'' })[random.uintLessThan(usize, 3)];
        if (try suffix(arena, "", quote, typed.items)) |text| {
            const close: u8 = if (quote == 0) '"' else quote;
            const body = if (quote == 0) text[1 .. text.len - 1] else text[0 .. text.len - 1];
            try testing.expectEqual(close, text[text.len - 1]);
            try testing.expect(std.mem.indexOfScalar(u8, body, close) == null);
            try testing.expect(std.mem.indexOfAny(u8, body, "\n\x1b") == null);
            if (close == '"') try testing.expect(std.mem.indexOfAny(u8, body, "`$\\!") == null);
        }

        // And the same text as git output.
        _ = try diff.trim(arena, typed.items, .small, .secrets);
    }
}
