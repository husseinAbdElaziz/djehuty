//! Cuts the output of "git diff -p" down to what a model needs.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const redact = @import("../../redact.zig").redact;
const sanitize = @import("../../sanitize.zig");
const file_kind = @import("file_kind.zig");
const holdsSecrets = file_kind.holdsSecrets;
const isNoise = file_kind.isNoise;
const weightOf = file_kind.weightOf;

pub const Size = struct {
    max_told: usize,
    /// Each file gets at most 1/share_of of the space that's left.
    share_of: usize,

    /// A model on this machine is small, and slow with long text.
    pub const small: Size = .{ .max_told = 4000, .share_of = 3 };
    /// A cloud model can read more files.
    pub const large: Size = .{ .max_told = 24_000, .share_of = 8 };
};
/// What the model may not read.
pub const Hide = enum {
    /// The Apple model reads it all.
    nothing,
    /// The text of key files like `.env`.
    key_files,
    /// Also passwords, tokens and keys in the other files.
    secrets,

    /// `redacts` is the `privacy.redact` setting. Key files are hidden without it too.
    pub fn of(sees_secrets: bool, redacts: bool) Hide {
        if (sees_secrets) return .nothing;
        return if (redacts) .secrets else .key_files;
    }
};

/// With less space than this we only list the file names.
const min_room = 200;
const max_line = 200;
/// A line is cut to this before we look for secrets in it.
/// One line of 400 KB, like a minified file, takes the secret filter seconds.
const max_scanned = 10 * max_line;

/// One changed file, as "git diff -p" printed it.
const File = struct {
    name: []const u8,
    /// The lines after its name.
    text: []const u8,
    added: usize = 0,
    deleted: usize = 0,
    /// Deleted, so its text says nothing about the change.
    gone: bool = false,
    /// The heaviest file goes first.
    weight: usize = 0,
};

/// The model writes about what it reads first, so the biggest change goes first,
/// and code counts more than docs and tests.
/// Each file gets a share of the space, so one big file doesn't hide the others.
pub fn trim(arena: Allocator, raw: []const u8, size: Size, hide: Hide) Allocator.Error![]const u8 {
    const mark = "diff --git ";
    const start = if (std.mem.startsWith(u8, raw, mark))
        0
    else if (std.mem.indexOf(u8, raw, "\n" ++ mark)) |at|
        at + 1
    else
        raw.len;

    var files: std.ArrayList(File) = .empty;
    var parts = std.mem.splitSequence(u8, raw[start..], "\n" ++ mark);
    while (parts.next()) |part| {
        const file = readFile(if (std.mem.startsWith(u8, part, mark)) part[mark.len..] else part) orelse continue;
        try files.append(arena, file);
    }
    return write(arena, files.items, size, hide);
}

/// The same for "git diff --numstat": only the names and how many lines changed.
/// For a change that is too big to read.
pub fn trimStat(arena: Allocator, raw: []const u8, size: Size) Allocator.Error![]const u8 {
    var files: std.ArrayList(File) = .empty;
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        var cols = std.mem.splitScalar(u8, line, '\t');
        // A binary file has "-" for both numbers.
        const added = std.fmt.parseInt(usize, cols.first(), 10) catch 0;
        const deleted = std.fmt.parseInt(usize, cols.next() orelse continue, 10) catch 0;
        const name = cols.rest();
        if (name.len == 0) continue;
        try files.append(arena, .{ .name = name, .text = "", .added = added, .deleted = deleted, .weight = (added + deleted) * weightOf(name) });
    }
    return write(arena, files.items, size, .nothing);
}

fn write(arena: Allocator, files: []File, size: Size, hide: Hide) Allocator.Error![]const u8 {
    if (files.len == 0) return "";
    // Files with the same weight keep git's order.
    std.mem.sort(File, files, {}, struct {
        fn first(_: void, a: File, b: File) bool {
            return a.weight > b.weight;
        }
    }.first);
    var added: usize = 0;
    var deleted: usize = 0;
    for (files) |file| {
        added += file.added;
        deleted += file.deleted;
    }

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{d} file{s} changed, {d} insertions(+), {d} deletions(-)\n", .{
        files.len, if (files.len == 1) "" else "s", added, deleted,
    });
    for (files, 0..) |file, i| {
        const room = size.max_told -| out.items.len;
        if (room < min_room) {
            try alsoChanged(arena, &out, files[i..], room);
            break;
        }
        try oneFile(arena, &out, file, room / @min(files.len - i, size.share_of), hide);
    }
    return out.items;
}

/// `part` is the diff of one file, from "a/name b/name" on.
fn readFile(part: []const u8) ?File {
    const eol = std.mem.indexOfScalar(u8, part, '\n') orelse part.len;
    const names = part[0..eol];
    const name = if (std.mem.indexOf(u8, names, " b/")) |at| names[at + 3 ..] else names;
    if (name.len == 0) return null;
    var file: File = .{ .name = name, .text = part[@min(eol + 1, part.len)..] };
    var in_text = false;
    var lines = std.mem.splitScalar(u8, file.text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "@@")) {
            in_text = true;
        } else if (!in_text) {
            if (std.mem.startsWith(u8, line, "deleted file")) file.gone = true;
        } else if (line.len > 0 and line[0] == '+') {
            file.added += 1;
        } else if (line.len > 0 and line[0] == '-') {
            file.deleted += 1;
        }
    }
    file.weight = (file.added + file.deleted) * weightOf(name);
    return file;
}

/// Writes the file name, what happened to it, and the changed lines that fit in `room`.
fn oneFile(arena: Allocator, out: *std.ArrayList(u8), file: File, room: usize, hide: Hide) Allocator.Error!void {
    const begin = out.items.len;
    try out.appendSlice(arena, "\nFile: ");
    try out.appendSlice(arena, sanitize.cut(file.name, max_line));
    if (!file.gone and file.added + file.deleted > 0) try out.print(arena, " (+{d} -{d})", .{ file.added, file.deleted });
    try out.append(arena, '\n');

    // The text of a deleted file or of a lock file says nothing about the change.
    // A new key in a key file has no line that says it's a key.
    const skip_text = file.gone or isNoise(file.name) or (hide != .nothing and holdsSecrets(file.name));
    // Hide secrets before the cut to what we show. Half a secret is hard to find.
    const body = if (hide == .secrets and !skip_text) try redact(arena, try shortLines(arena, file.text)) else file.text;
    var in_text = false;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        var text = line;
        var lead: []const u8 = "";
        if (std.mem.startsWith(u8, line, "@@")) {
            in_text = true;
            if (skip_text) return;
            // In "@@ -3,0 +4,6 @@ fn login()" only the name helps.
            text = if (std.mem.indexOfPos(u8, line, 2, "@@")) |at| std.mem.trim(u8, line[at + 2 ..], " ") else "";
            lead = "@@ ";
        } else if (!in_text) {
            // The lines before the first "@@" say what happened to the file.
            if (std.mem.startsWith(u8, line, "deleted file")) {
                text = "deleted file";
            } else if (std.mem.startsWith(u8, line, "new file")) {
                text = "new file";
            } else if (!std.mem.startsWith(u8, line, "rename ") and !std.mem.startsWith(u8, line, "Binary files ")) {
                continue;
            }
        } else if (line.len > 0 and std.mem.trim(u8, line[1..], " \t\r").len == 0) {
            // An empty line that was added or removed.
            continue;
        }
        // Skip git's "\ No newline at end of file".
        if (text.len == 0 or text[0] == '\\') continue;
        const piece = sanitize.cut(text, max_line);
        if (out.items.len - begin + lead.len + piece.len + 1 > room) {
            try out.appendSlice(arena, "...\n");
            return;
        }
        try out.appendSlice(arena, lead);
        try out.appendSlice(arena, piece);
        try out.append(arena, '\n');
    }
}

/// `text` with no line longer than `max_scanned`. We show far less of a line than that.
fn shortLines(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    // Most diffs have no long line, and then we copy nothing.
    if (!hasLongLine(text)) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, text.len);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.appendAssumeCapacity('\n');
        first = false;
        out.appendSliceAssumeCapacity(sanitize.cut(line, max_scanned));
    }
    return out.items;
}

fn hasLongLine(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > max_scanned) return true;
    }
    return false;
}

/// Lists the names of the files that didn't fit, while there's `room`.
fn alsoChanged(arena: Allocator, out: *std.ArrayList(u8), files: []const File, room: usize) Allocator.Error!void {
    const lead = "\nAlso changed: ";
    // Space for " and 123 more".
    const tail = 20;
    var used: usize = lead.len;
    var shown: usize = 0;
    for (files) |file| {
        const name = sanitize.cut(file.name, max_line);
        if (used + name.len + 2 + tail > room) break;
        try out.appendSlice(arena, if (shown == 0) lead else ", ");
        try out.appendSlice(arena, name);
        used += name.len + 2;
        shown += 1;
    }
    if (shown == 0) return;
    if (shown < files.len) try out.print(arena, " and {d} more", .{files.len - shown});
    try out.append(arena, '\n');
}

test "the changes are cut down for the model" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        \\diff --git a/old.txt b/old.txt
        \\deleted file mode 100644
        \\index 3333333..0000000
        \\--- a/old.txt
        \\+++ /dev/null
        \\@@ -1,2 +0,0 @@
        \\-gone one
        \\-gone two
        \\diff --git a/src/auth.ts b/src/auth.ts
        \\index 1111111..2222222 100644
        \\--- a/src/auth.ts
        \\+++ b/src/auth.ts
        \\@@ -3,0 +4,5 @@ export function login(user: string) {
        \\+export function logout() {
        \\+
        \\+  session.clear();
        \\+}
        \\\ No newline at end of file
        \\diff --git a/yarn.lock b/yarn.lock
        \\index 4444444..5555555 100644
        \\--- a/yarn.lock
        \\+++ b/yarn.lock
        \\@@ -1,0 +2,3 @@
        \\+lock line
        \\
    ;
    // Removes line numbers, empty lines, and the text of deleted files and lock files.
    // Function names stay.
    const want =
        \\3 files changed, 5 insertions(+), 2 deletions(-)
        \\
        \\File: src/auth.ts (+4 -0)
        \\@@ export function login(user: string) {
        \\+export function logout() {
        \\+  session.clear();
        \\+}
        \\
        \\File: old.txt
        \\deleted file
        \\
        \\File: yarn.lock (+1 -0)
        \\
    ;
    try testing.expectEqualStrings(want, try trim(arena, raw, .small, .nothing));

    // New and renamed files are marked.
    const more =
        \\diff --git a/a.txt b/b.txt
        \\similarity index 100%
        \\rename from a.txt
        \\rename to b.txt
        \\diff --git a/new.txt b/new.txt
        \\new file mode 100644
        \\index 0000000..1111111
        \\--- /dev/null
        \\+++ b/new.txt
        \\@@ -0,0 +1 @@
        \\+hello
        \\
    ;
    try testing.expectEqualStrings(
        \\2 files changed, 1 insertions(+), 0 deletions(-)
        \\
        \\File: new.txt (+1 -0)
        \\new file
        \\+hello
        \\
        \\File: b.txt
        \\rename from a.txt
        \\rename to b.txt
        \\
    , try trim(arena, more, .small, .nothing));

    try testing.expectEqualStrings("", try trim(arena, "", .small, .nothing));
    try testing.expectEqualStrings("", try trim(arena, "warning: not a diff\n", .small, .nothing));
}

/// The diff of one file with `lines` new lines.
fn addedFile(arena: Allocator, raw: *std.ArrayList(u8), name: []const u8, lines: usize) !void {
    try raw.print(arena, "diff --git a/{s} b/{s}\n--- a/{s}\n+++ b/{s}\n@@ -0,0 +1,{d} @@\n", .{ name, name, name, name, lines });
    for (0..lines) |l| try raw.print(arena, "+line {d} of {s}\n", .{ l, name });
}

/// The files in the order the model reads them.
fn order(arena: Allocator, text: []const u8) ![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "File: ")) continue;
        const name = line["File: ".len..];
        try names.appendSlice(arena, name[0 .. std.mem.indexOfScalar(u8, name, ' ') orelse name.len]);
        try names.append(arena, ' ');
    }
    return names.items;
}

test "a change that is too big to read is told by its file names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw = "3\t0\tREADME.md\n-\t-\tlogo.png\n120\t40\tsrc/auth.ts\n";
    try testing.expectEqualStrings(
        \\3 files changed, 123 insertions(+), 40 deletions(-)
        \\
        \\File: src/auth.ts (+120 -40)
        \\
        \\File: README.md (+3 -0)
        \\
        \\File: logo.png
        \\
    , try trimStat(arena, raw, .small));
    try testing.expectEqualStrings("", try trimStat(arena, "", .small));
}

test "a very long line is cut before we look for secrets" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const short = "+one\n+two\n";
    // Nothing to cut, so it's the same memory.
    try testing.expectEqual(short.ptr, (try shortLines(arena, short)).ptr);
    const long: [max_scanned + 500]u8 = @splat('x');
    const text = try shortLines(arena, "+a\n" ++ long ++ "\n+b");
    try testing.expectEqual(@as(usize, 3 + max_scanned + 3), text.len);
    try testing.expect(std.mem.endsWith(u8, text, "x\n+b"));
}

test "the main file comes first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // git sorts files by name, so the docs and a big test would come before the code.
    var raw: std.ArrayList(u8) = .empty;
    try addedFile(arena, &raw, "README.md", 2);
    try addedFile(arena, &raw, "package-lock.json", 500);
    try addedFile(arena, &raw, "src/app.test.ts", 30);
    try addedFile(arena, &raw, "src/app.ts", 10);
    try testing.expectEqualStrings(
        "src/app.ts src/app.test.ts README.md package-lock.json ",
        try order(arena, try trim(arena, raw.items, .small, .nothing)),
    );

    // With the same size: code, then docs, then tests. Equal ones keep git's order.
    raw = .empty;
    for ([_][]const u8{ "FooTest.java", "CHANGELOG", "docs/guide.html", "spec/user_spec.rb", "src/specs_data.zig", "tests/a.py" }) |name| {
        try addedFile(arena, &raw, name, 1);
    }
    try testing.expectEqualStrings(
        "src/specs_data.zig CHANGELOG docs/guide.html FooTest.java spec/user_spec.rb tests/a.py ",
        try order(arena, try trim(arena, raw.items, .small, .nothing)),
    );

    // Much more docs than code, so the commit is about the docs.
    raw = .empty;
    try addedFile(arena, &raw, "README.md", 200);
    try addedFile(arena, &raw, "src/version.ts", 1);
    try testing.expectEqualStrings("README.md src/version.ts ", try order(arena, try trim(arena, raw.items, .small, .nothing)));
}

test "a big change stays small" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var raw: std.ArrayList(u8) = .empty;
    for (0..20) |n| try addedFile(arena, &raw, try std.fmt.allocPrint(arena, "src/file{d}.ts", .{n}), 300);
    const text = try trim(arena, raw.items, .small, .nothing);
    try testing.expect(text.len <= Size.small.max_told + 100);
    try testing.expect(std.mem.startsWith(u8, text, "20 files changed, 6000 insertions(+), 0 deletions(-)\n"));
    // The first file gets a third of the space, so a big one can't take it all.
    const first = std.mem.indexOf(u8, text, "File: src/file0.ts").?;
    const second = std.mem.indexOf(u8, text, "File: src/file1.ts").?;
    try testing.expect(second - first > 1000 and second - first < 1500);
    try testing.expect(std.mem.indexOf(u8, text, "File: src/file4.ts") != null);
    try testing.expect(std.mem.indexOf(u8, text, "...\n") != null);
    // Files that don't fit are only listed by name.
    try testing.expect(std.mem.indexOf(u8, text, "\nAlso changed: src/file") != null);
    try testing.expect(std.mem.endsWith(u8, text, " more\n"));

    // A single file gets all the space.
    raw = .empty;
    try addedFile(arena, &raw, "src/big.ts", 1000);
    const alone = try trim(arena, raw.items, .small, .nothing);
    try testing.expect(alone.len > Size.small.max_told - 100 and alone.len <= Size.small.max_told + 100);

    // A very long line is cut too.
    const long: [5000]u8 = @splat('x');
    const one = try std.mem.concat(arena, u8, &.{ "diff --git a/min.css b/min.css\n@@ -1 +1 @@\n+", &long, "\n" });
    try testing.expect((try trim(arena, one, .small, .nothing)).len < 300);
}

test "secrets are hidden before the text is cut" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The token starts right before the cut at `max_line`.
    const pad: [max_line - 12]u8 = @splat('x');
    const raw = try std.mem.concat(arena, u8, &.{
        "diff --git a/a.ts b/a.ts\n@@ -1 +1,2 @@\n+",                                    &pad,                                                                " ghp_0123456789abcdefghijklmnopqrstuvwxyz\n+password = \"hunter2\"\n",
        "diff --git a/certs/site.pem b/certs/site.pem\n@@ -2 +2 @@\n-MIIold\n+MIInew\n", "diff --git a/.env.local b/.env.local\n@@ -1 +1 @@\n+PLAIN=value\n",
    });
    const text = try trim(arena, raw, .large, .secrets);
    for ([_][]const u8{ "ghp_", "hunter2", "MII", "PLAIN" }) |secret| {
        try testing.expect(std.mem.indexOf(u8, text, secret) == null);
    }
    // The names stay, they say what the change is about.
    for ([_][]const u8{ "File: a.ts", "File: certs/site.pem", "File: .env.local" }) |name| {
        try testing.expect(std.mem.indexOf(u8, text, name) != null);
    }
}

test "a key file goes by name only, also when secrets are not hidden" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = "diff --git a/a.ts b/a.ts\n@@ -1 +1 @@\n+password = \"hunter2\"\n" ++
        "diff --git a/.env b/.env\n@@ -1 +1 @@\n+PLAIN=value\n";
    const text = try trim(arena, raw, .large, .key_files);
    try testing.expect(std.mem.indexOf(u8, text, "File: .env") != null);
    try testing.expect(std.mem.indexOf(u8, text, "PLAIN") == null);
    try testing.expect(std.mem.indexOf(u8, text, "hunter2") != null);
    // The Apple model reads it all.
    try testing.expect(std.mem.indexOf(u8, try trim(arena, raw, .small, .nothing), "PLAIN") != null);

    try testing.expectEqual(Hide.nothing, Hide.of(true, true));
    try testing.expectEqual(Hide.secrets, Hide.of(false, true));
    try testing.expectEqual(Hide.key_files, Hide.of(false, false));
}

test "a cloud model reads more files" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var raw: std.ArrayList(u8) = .empty;
    for (0..40) |n| try addedFile(arena, &raw, try std.fmt.allocPrint(arena, "src/file{d}.ts", .{n}), 300);
    const small = try trim(arena, raw.items, .small, .secrets);
    const large = try trim(arena, raw.items, .large, .secrets);
    try testing.expect(large.len <= Size.large.max_told + 100);
    try testing.expect(std.mem.count(u8, large, "\nFile: ") > 3 * std.mem.count(u8, small, "\nFile: "));
}
