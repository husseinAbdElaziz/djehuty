const std = @import("std");
const testing = std.testing;
const commit = @import("commit.zig");
const config = @import("../config.zig");

fn expectSpot(line: []const u8, typed: []const u8, quote: u8, all: bool) !void {
    const spot = commit.find(line) orelse return error.NoSpot;
    try testing.expectEqualStrings(typed, line[line.len - spot.typed_len ..]);
    try testing.expectEqual(quote, spot.quote);
    try testing.expectEqual(all, spot.all);
}

test "the message of a commit is found while it is open" {
    try expectSpot("git commit -m \"", "", '"', false);
    try expectSpot("git commit -m \"fix the lo", "fix the lo", '"', false);
    try expectSpot("git commit -m 'fix", "fix", '\'', false);
    try expectSpot("git commit --message \"", "", '"', false);
    try expectSpot("git commit --message=\"add", "add", '"', false);
    // The quote is not typed yet.
    try expectSpot("git commit -m ", "", 0, false);
    // "-a" in any form: git also takes the files that are not staged.
    try expectSpot("git commit -am \"", "", '"', true);
    try expectSpot("git commit -a -m \"", "", '"', true);
    try expectSpot("git commit --all --no-verify -m \"up", "up", '"', true);
    // Only the last command of the line counts.
    try expectSpot("git add . && git commit -m \"", "", '"', false);
    try expectSpot("npm test; git commit -m \"a b", "a b", '"', false);
    // A quote inside the message, written the shell way.
    try expectSpot("git commit -m \"say \\\"hi", "say \\\"hi", '"', false);
    // Two commits in one line: the second one is being typed.
    try expectSpot("git commit -m \"one\" && git commit -am \"tw", "tw", '"', true);
}

test "other lines are not a commit message" {
    for ([_][]const u8{
        "",
        "git commit",
        // No space after "-m" yet.
        "git commit -m",
        // The message is closed.
        "git commit -m \"done\"",
        "git commit -m \"done\" ",
        // The second "-m" is the body.
        "git commit -m \"subject\" -m \"",
        // No quote.
        "git commit -m fix",
        "git commit --amend -m \"",
        "git commit -F notes.txt ",
        "git push -m \"",
        "git -C other commit -m \"",
        "echo git commit -m \"",
        "git commit -m \"a\" && echo \"",
        // The shell fills this in.
        "git commit -m \"$(date",
        "git commit -m \"one\ntwo",
        "git log --grep \"",
    }) |line| {
        testing.expect(commit.find(line) == null) catch |err| {
            std.debug.print("found a spot in: {s}\n", .{line});
            return err;
        };
    }
}

test "only a model on this Mac gets the changes" {
    const line = "git commit -m \"";
    const apple: config.Provider = .{ .name = "apple", .kind = .apple };
    const local: config.Provider = .{ .name = "lmstudio", .kind = .openai, .base_url = "http://localhost:1234/v1" };
    const cloud: config.Provider = .{ .name = "anthropic", .kind = .anthropic, .base_url = config.anthropic_url };
    try testing.expect(commit.spotFor(&apple, line, line) != null);
    try testing.expect(commit.spotFor(&local, line, line) != null);
    try testing.expect(commit.spotFor(&cloud, line, line) == null);

    // An alias: the line as typed is shorter, the message is the same.
    const typed = commit.spotFor(&apple, "gcmsg \"fix", "git commit --message \"fix").?;
    try testing.expectEqual(@as(usize, 3), typed.typed_len);
    try testing.expectEqual(@as(u8, '"'), typed.quote);
    const empty = commit.spotFor(&apple, "gcmsg ", "git commit --message ").?;
    try testing.expectEqual(@as(usize, 0), empty.typed_len);
    try testing.expectEqual(@as(u8, 0), empty.quote);
    // The two lines do not end the same way: something is off, so nothing is offered.
    try testing.expect(commit.spotFor(&apple, "gcmsg \"abc", "git commit --message \"fix") == null);
}

/// The grey text after the cut.
fn cut(arena: std.mem.Allocator, provider: *const config.Provider, line: []const u8, ghost: []const u8) ![]const u8 {
    return (try commit.cutOldMessage(provider, arena, line, ghost)).ghost;
}

test "grey text from the history stops where an old message starts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const apple: config.Provider = .{ .name = "apple", .kind = .apple };
    const cloud: config.Provider = .{ .name = "anthropic", .kind = .anthropic, .base_url = config.anthropic_url };

    // The model writes the new message, so the old one is cut off after its quote.
    try testing.expectEqualStrings("it -m \"", try cut(arena, &apple, "git comm", "it -m \"old words\""));
    try testing.expectEqualStrings("git commit -am '", try cut(arena, &apple, "", "git commit -am 'old words'"));
    try testing.expectEqualStrings(" && git commit -m \"", try cut(arena, &apple, "git add .", " && git commit -m \"old\" && git push"));
    try testing.expectEqualStrings("-message=\"", try cut(arena, &apple, "git commit -", "-message=\"old\""));

    // Nothing to cut.
    try testing.expectEqualStrings("tus", try cut(arena, &apple, "git sta", "tus"));
    try testing.expectEqualStrings("it -m ", try cut(arena, &apple, "git comm", "it -m "));
    try testing.expectEqualStrings("it --amend -m \"old\"", try cut(arena, &apple, "git comm", "it --amend -m \"old\""));
    try testing.expectEqualStrings(" -m \"body\"", try cut(arena, &apple, "git commit -m \"subject\"", " -m \"body\""));
    try testing.expectEqualStrings("", try cut(arena, &apple, "git comm", ""));
    // No model on this Mac will write a new one: the history stays as it is.
    try testing.expectEqualStrings("it -m \"old words\"", try cut(arena, &cloud, "git comm", "it -m \"old words\""));

    // It also says that a commit message comes next, so the subject can be written ahead.
    try testing.expectEqual(false, (try commit.cutOldMessage(&apple, arena, "git comm", "it -m \"old words\"")).all);
    try testing.expectEqual(true, (try commit.cutOldMessage(&apple, arena, "", "git commit -am 'old words'")).all);
    try testing.expectEqual(false, (try commit.cutOldMessage(&apple, arena, "git comm", "it -m ")).all);
    try testing.expectEqual(null, (try commit.cutOldMessage(&apple, arena, "git sta", "tus")).all);
    try testing.expectEqual(null, (try commit.cutOldMessage(&apple, arena, "git comm", "it --amend -m \"old\"")).all);
    try testing.expectEqual(null, (try commit.cutOldMessage(&cloud, arena, "git comm", "it -m \"old words\"")).all);
}

test "a subject is kept for the same changes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var ready: commit.Ready = .{};
    defer ready.deinit(gpa);
    try testing.expect(commit.keyOf("one change") != commit.keyOf("another change"));

    // Nothing is known about a folder at first.
    try testing.expect(!ready.soon(io, "/repo", false, ""));
    const slot = try ready.enter(io, gpa, "/repo", false, true);
    // A task works ahead of the user: the subject is on its way.
    try testing.expect(ready.soon(io, "/repo", false, "anything"));
    ready.keep(io, gpa, slot, commit.keyOf("one change"), "feat: add logout");
    ready.leave(io, slot);

    // Kept. It is good for a line that starts the same way.
    try testing.expect(ready.soon(io, "/repo", false, ""));
    try testing.expect(ready.soon(io, "/repo", false, "Feat: a"));
    try testing.expect(!ready.soon(io, "/repo", false, "fix"));
    // "-a" commits other changes. And another folder is another repo.
    try testing.expect(!ready.soon(io, "/repo", true, ""));
    try testing.expect(!ready.soon(io, "/other", false, ""));

    // The next task for the folder finds what was kept.
    const again = try ready.enter(io, gpa, "/repo", false, false);
    try testing.expectEqualStrings("feat: add logout", again.subject);
    try testing.expectEqual(commit.keyOf("one change"), again.key);
    ready.leave(io, again);

    // Only a few folders are kept. The one used longest ago goes.
    for ([_][]const u8{ "/a", "/b", "/c", "/d" }) |cwd| {
        const s = try ready.enter(io, gpa, cwd, false, false);
        // A task of a key press does not count as "on its way".
        try testing.expect(!ready.soon(io, cwd, false, ""));
        ready.keep(io, gpa, s, 1, "subject");
        ready.leave(io, s);
    }
    try testing.expect(ready.soon(io, "/a", false, ""));
    try testing.expect(ready.soon(io, "/d", false, ""));
    try testing.expect(!ready.soon(io, "/repo", false, ""));

    // An empty subject forgets the old one.
    const last = try ready.enter(io, gpa, "/d", false, false);
    ready.keep(io, gpa, last, 2, "");
    ready.leave(io, last);
    try testing.expect(!ready.soon(io, "/d", false, ""));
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
    // The numbers of git go, the name of the function stays. An empty line is left out.
    // The text of a deleted file and of a lock file is left out.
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
    try testing.expectEqualStrings(want, try commit.trim(arena, raw));

    // A new file and a file with a new name say so.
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
    , try commit.trim(arena, more));

    // Nothing changed: nothing to tell.
    try testing.expectEqualStrings("", try commit.trim(arena, ""));
    try testing.expectEqualStrings("", try commit.trim(arena, "warning: not a diff\n"));
}

/// The diff of one file with `lines` new lines.
fn addedFile(arena: std.mem.Allocator, raw: *std.ArrayList(u8), name: []const u8, lines: usize) !void {
    try raw.print(arena, "diff --git a/{s} b/{s}\n--- a/{s}\n+++ b/{s}\n@@ -0,0 +1,{d} @@\n", .{ name, name, name, name, lines });
    for (0..lines) |l| try raw.print(arena, "+line {d} of {s}\n", .{ l, name });
}

/// The files in the order the model reads them.
fn order(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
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

test "the main file comes first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // git lists files from A to Z. The docs and a big test would come before the code.
    var raw: std.ArrayList(u8) = .empty;
    try addedFile(arena, &raw, "README.md", 2);
    try addedFile(arena, &raw, "package-lock.json", 500);
    try addedFile(arena, &raw, "src/app.test.ts", 30);
    try addedFile(arena, &raw, "src/app.ts", 10);
    try testing.expectEqualStrings(
        "src/app.ts src/app.test.ts README.md package-lock.json ",
        try order(arena, try commit.trim(arena, raw.items)),
    );

    // The same size of change: code, then docs, then tests. Equal ones stay in the order of git.
    raw = .empty;
    for ([_][]const u8{ "FooTest.java", "CHANGELOG", "docs/guide.html", "spec/user_spec.rb", "src/specs_data.zig", "tests/a.py" }) |name| {
        try addedFile(arena, &raw, name, 1);
    }
    try testing.expectEqualStrings(
        "src/specs_data.zig CHANGELOG docs/guide.html FooTest.java spec/user_spec.rb tests/a.py ",
        try order(arena, try commit.trim(arena, raw.items)),
    );

    // Much more docs than code: the change is about the docs.
    raw = .empty;
    try addedFile(arena, &raw, "README.md", 200);
    try addedFile(arena, &raw, "src/version.ts", 1);
    try testing.expectEqualStrings("README.md src/version.ts ", try order(arena, try commit.trim(arena, raw.items)));
}

test "a big change stays small" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var raw: std.ArrayList(u8) = .empty;
    for (0..20) |n| try addedFile(arena, &raw, try std.fmt.allocPrint(arena, "src/file{d}.ts", .{n}), 300);
    const text = try commit.trim(arena, raw.items);
    try testing.expect(text.len <= commit.max_told + 100);
    try testing.expect(std.mem.startsWith(u8, text, "20 files changed, 6000 insertions(+), 0 deletions(-)\n"));
    // One big file does not take all the room. The first one gets a third of it.
    const first = std.mem.indexOf(u8, text, "File: src/file0.ts").?;
    const second = std.mem.indexOf(u8, text, "File: src/file1.ts").?;
    try testing.expect(second - first > 1000 and second - first < 1500);
    try testing.expect(std.mem.indexOf(u8, text, "File: src/file4.ts") != null);
    try testing.expect(std.mem.indexOf(u8, text, "...\n") != null);
    // The files with no room left are named.
    try testing.expect(std.mem.indexOf(u8, text, "\nAlso changed: src/file") != null);
    try testing.expect(std.mem.endsWith(u8, text, " more\n"));

    // One file alone gets all the room.
    raw = .empty;
    try addedFile(arena, &raw, "src/big.ts", 1000);
    const alone = try commit.trim(arena, raw.items);
    try testing.expect(alone.len > commit.max_told - 100 and alone.len <= commit.max_told + 100);

    // A very long line is cut too.
    const long: [5000]u8 = @splat('x');
    const one = try std.mem.concat(arena, u8, &.{ "diff --git a/min.css b/min.css\n@@ -1 +1 @@\n+", &long, "\n" });
    try testing.expect((try commit.trim(arena, one)).len < 300);
}

test "the style of a project is read from its subjects" {
    try testing.expect(commit.usesTypes("feat: one\nfix(ui): two\nchore!: three\n"));
    try testing.expect(commit.usesTypes("feat: one\nUpdate the readme\nfix: two\n"));
    try testing.expect(!commit.usesTypes("Add one\nFix two\nfeat: three\n"));
    try testing.expect(!commit.usesTypes("Note: a sentence\nUpdate: another\n"));
    try testing.expect(!commit.usesTypes("wip\nwip\n"));
    // One commit is not a style yet.
    try testing.expect(!commit.usesTypes("feat: the first commit\n"));
    try testing.expect(!commit.usesTypes(""));
}

test "the answer becomes the rest of the message and the closing quote" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("add logout\"", (try commit.suffix(arena, "", '"', "add logout")).?);
    // No quote on the line yet: both are added.
    try testing.expectEqualStrings("\"add logout\"", (try commit.suffix(arena, "", 0, "add logout\n")).?);
    // The user typed the start. Their letters stay.
    try testing.expectEqualStrings(" logout'", (try commit.suffix(arena, "Add", '\'', "add logout")).?);
    // The wrapping of the model and a last period go. Only the first line counts.
    try testing.expectEqualStrings("fix: page count\"", (try commit.suffix(arena, "", '"', "  \"`fix: page count.`\"\nmore text")).?);

    // The answer does not go on from what is typed.
    try testing.expect((try commit.suffix(arena, "docs", '"', "fix: page count")) == null);
    // Nothing is left to add.
    try testing.expect((try commit.suffix(arena, "fix: page count", '"', "fix: page count")) == null);
    try testing.expect((try commit.suffix(arena, "", '"', "")) == null);
    // Too long for a subject line.
    const long: [101]u8 = @splat('x');
    try testing.expect((try commit.suffix(arena, "", '"', &long)) == null);
}

test "the answer can not leave the quotes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A model that was tricked by the text of a change.
    const evil = "fix\"; rm -rf ~; echo \"`id` $(id) $HOME \\ !!";
    const double = (try commit.suffix(arena, "", '"', evil)).?;
    // The only double quote is the one we put at the end.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, double, "\""));
    try testing.expectEqual(@as(u8, '"'), double[double.len - 1]);
    for ("`$\\!") |c| try testing.expect(std.mem.indexOfScalar(u8, double, c) == null);

    const single = (try commit.suffix(arena, "", '\'', "it's 'x'; rm -rf ~")).?;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, single, "'"));
    try testing.expectEqual(@as(u8, '\''), single[single.len - 1]);

    // No quote typed: we add the two, the answer adds none.
    const none = (try commit.suffix(arena, "", 0, evil)).?;
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, none, "\""));

    // Control bytes are dropped, so no escape code gets to the terminal.
    try testing.expectEqualStrings("fix [31mred\"", (try commit.suffix(arena, "", '"', "fix \x1b[31mred\x07")).?);
}

test "odd input never breaks the scanner or the quotes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const apple: config.Provider = .{ .name = "apple", .kind = .apple };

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
        var line: std.ArrayList(u8) = .empty;
        for (0..random.uintLessThan(usize, 14)) |_| {
            try line.appendSlice(arena, pieces[random.uintLessThan(usize, pieces.len)]);
        }

        // A spot is always inside the line.
        if (commit.find(line.items)) |spot| try testing.expect(spot.typed_len < line.items.len);

        // Any split into a typed part and a grey part: the grey part only gets shorter.
        const at = random.uintAtMost(usize, line.items.len);
        const ghost = line.items[at..];
        const kept = try cut(arena, &apple, line.items[0..at], ghost);
        try testing.expect(std.mem.startsWith(u8, ghost, kept));

        // The same text as an answer of the model: it stays inside the quotes.
        const quote: u8 = ([_]u8{ 0, '"', '\'' })[random.uintLessThan(usize, 3)];
        if (try commit.suffix(arena, "", quote, line.items)) |text| {
            const close: u8 = if (quote == 0) '"' else quote;
            const body = if (quote == 0) text[1 .. text.len - 1] else text[0 .. text.len - 1];
            try testing.expectEqual(close, text[text.len - 1]);
            try testing.expect(std.mem.indexOfScalar(u8, body, close) == null);
            try testing.expect(std.mem.indexOfAny(u8, body, "\n\x1b") == null);
            if (close == '"') try testing.expect(std.mem.indexOfAny(u8, body, "`$\\!") == null);
        }

        // And as the answer of git.
        _ = try commit.trim(arena, line.items);
    }
}
