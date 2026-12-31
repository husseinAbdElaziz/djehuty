//! Rows that come from the history: whole lines, words, URLs and folders.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const Item = base.Item;
const max_items = base.max_items;
const Sources = base.Sources;
const history = @import("../history.zig");
const History = history.History;
const Menu = @import("../menu.zig").Menu;
const platform = @import("../platform.zig");
const shell_words = @import("shell_words.zig");
const Fixture = @import("fixture.zig").Fixture;
const expectTexts = @import("fixture.zig").expectTexts;

/// What a path on the line can end with.
const slashes = if (platform.is_windows) "/\\" else "/";

/// Max rows from words you typed before.
const max_learned = 6;
/// Max rows that are a whole line from the history.
const max_lines = 3;

/// "cd dje" can also go to a folder in another place. `spots` has the ones you use most,
/// best first. They go after the folders here.
pub fn addJumps(arena: Allocator, m: *Menu, src: Sources, spots: []const history.Spot) Allocator.Error!void {
    var out: std.ArrayList(Item) = .empty;
    try out.ensureTotalCapacity(arena, m.items.len + spots.len);
    out.appendSliceAssumeCapacity(m.items);
    for (spots) |spot| {
        if (out.items.len >= max_items) break;
        if (std.mem.eql(u8, spot.path, src.cwd) or shell_words.hasControl(spot.path)) continue;
        // It may be gone by now.
        const st = Io.Dir.cwd().statFile(src.io, spot.path, .{}) catch continue;
        if (st.kind != .directory) continue;

        const parent = std.fs.path.dirname(spot.path) orelse continue;
        const name = std.fs.path.basename(spot.path);
        var text: std.ArrayList(u8) = .empty;
        if (std.mem.eql(u8, parent, src.cwd)) {
            // It's in this folder, so the short name is enough.
        } else if (below(spot.path, src.home)) |rest| {
            try text.appendSlice(arena, "~/");
            try shell_words.escape(arena, &text, rest[0 .. rest.len - name.len]);
        } else {
            try shell_words.escape(arena, &text, spot.path[0 .. spot.path.len - name.len]);
        }
        try shell_words.escape(arena, &text, name);
        try text.append(arena, '/');
        if (platform.is_windows) std.mem.replaceScalar(u8, text.items, '/', '\\');
        var dup = false;
        for (out.items) |item| {
            if (std.mem.eql(u8, item.text, text.items)) dup = true;
        }
        if (dup) continue;
        const where = if (below(parent, src.home)) |rest| try std.fmt.allocPrint(arena, "~/{s}", .{rest}) else parent;
        out.appendAssumeCapacity(.{
            .kind = .jump,
            .text = text.items,
            .display = try std.fmt.allocPrint(arena, "{s}/", .{name}),
            .desc = where,
        });
    }
    m.items = out.items;
}

const max_urls = 8;

/// The next part of the URLs you used before: the host, then one folder at a time.
/// These rows go first.
pub fn addUrls(arena: Allocator, m: *Menu, hist: *History, q: history.Query) Allocator.Error!void {
    var parts: [max_urls]history.UrlPart = undefined;
    const n = hist.urlParts(m.url, q, &parts);
    var out: std.ArrayList(Item) = .empty;
    try out.ensureTotalCapacity(arena, n + m.items.len);
    for (parts[0..n]) |part| {
        const rest = part.text[m.url.len..];
        if (shell_words.hasControl(rest)) continue;
        // Keep what is typed as it is, so the shell still finds the row.
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(arena, m.url);
        try shell_words.escape(arena, &text, rest);
        const is_folder = part.text[part.text.len - 1] == '/';
        const path_at = (std.mem.indexOf(u8, part.text, "://") orelse 0) + 3;
        const name_end = part.text.len - @intFromBool(is_folder);
        const is_host = std.mem.indexOfScalarPos(u8, part.text[0..name_end], path_at, '/') == null;
        const name_at = if (is_host) 0 else std.mem.lastIndexOfScalar(u8, part.text[0..name_end], '/').? + 1;
        out.appendAssumeCapacity(.{
            .kind = if (is_host) .host else if (is_folder) .folder else .file,
            .text = text.items,
            // Copy it, the history can change after we unlock it.
            .display = try arena.dupe(u8, part.text[name_at..]),
            .desc = "history",
        });
    }
    out.appendSliceAssumeCapacity(m.items[0..@min(m.items.len, max_items - out.items.len)]);
    m.items = out.items;
}

/// The part of `path` after `dir` and its slash. Null when `path` isn't inside `dir`.
fn below(path: []const u8, dir: []const u8) ?[]const u8 {
    if (dir.len < 2 or path.len <= dir.len + 1) return null;
    if (!std.mem.startsWith(u8, path, dir) or path[dir.len] != '/') return null;
    return path[dir.len + 1 ..];
}

/// Sorts the rows by how much you use them here, and adds rows from the history.
/// Whole lines from the history go on top.
pub fn applyHistory(arena: Allocator, m: *Menu, hist: *History, buffer: []const u8, q: history.Query) Allocator.Error!void {
    if (m.token_len > buffer.len) return;
    const head = buffer[0 .. buffer.len - m.token_len];
    const pinned: usize = if (m.strong) 1 else 0;

    // Finds a row by its text. "src/" and "src" count as the same.
    var by_text: std.StringHashMapUnmanaged(u32) = .empty;
    try by_text.ensureTotalCapacity(arena, @intCast(m.items.len));
    for (m.items, 0..) |item, i| {
        const slot = by_text.getOrPutAssumeCapacity(std.mem.trimEnd(u8, item.text, slashes));
        if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
    }
    var rows: std.ArrayList(Item) = .empty;
    try rows.ensureTotalCapacity(arena, m.items.len + max_learned);
    rows.appendSliceAssumeCapacity(m.items);
    const weights = try arena.alloc(f32, m.items.len + max_learned);
    @memset(weights, 0);

    var learned: [max_learned]history.Word = undefined;
    var n_learned: usize = 0;
    var it = hist.words(buffer, head.len, q);
    while (it.next()) |word| {
        if (rowFor(&by_text, word.text)) |i| {
            weights[i] += word.w;
            continue;
        }
        // A word you typed only once can be a typo.
        if (!m.open or word.uses < 2) continue;
        if (word.text.len <= m.token_len or word.text.len > 60 or !shell_words.isSafe(word.text)) continue;
        if (n_learned == max_learned and word.w <= learned[n_learned - 1].w) continue;
        var at: usize = @min(n_learned, max_learned - 1);
        while (at > 0 and learned[at - 1].w < word.w) : (at -= 1) learned[at] = learned[at - 1];
        learned[at] = word;
        if (n_learned < max_learned) n_learned += 1;
    }
    for (learned[0..n_learned]) |word| {
        weights[rows.items.len] = word.w;
        // Copy it, the history can change after we unlock it.
        rows.appendAssumeCapacity(.{ .kind = .learned, .text = try arena.dupe(u8, word.text), .desc = "history" });
    }

    // Most used first. Rows never used keep their order.
    const items = rows.items;
    var i: usize = pinned + 1;
    while (i < items.len) : (i += 1) {
        const item = items[i];
        const w = weights[i];
        var j = i;
        while (j > pinned and weights[j - 1] < w) : (j -= 1) {
            items[j] = items[j - 1];
            weights[j] = weights[j - 1];
        }
        items[j] = item;
        weights[j] = w;
    }

    var line_buf: [history.WordIter.max_lines][]const u8 = undefined;
    const lines = it.lines(&line_buf);
    var out: std.ArrayList(Item) = .empty;
    try out.ensureTotalCapacity(arena, items.len + max_lines);
    out.appendSliceAssumeCapacity(items[0..pinned]);
    for (lines) |line| {
        if (out.items.len == pinned + max_lines) break;
        if (line.len > 200 or std.mem.indexOfScalar(u8, line, '\n') != null) continue;
        // We already have a row for this. "cd src" is the folder row "src/".
        var dup = false;
        const rest = std.mem.trimEnd(u8, line[head.len..], slashes);
        for (items) |item| {
            if (std.mem.eql(u8, std.mem.trimEnd(u8, item.text, slashes), rest)) dup = true;
        }
        if (dup) continue;
        // Skip a line that can't work here, like "cd" to a folder that isn't here.
        if (q.check) |check| {
            if (!check.okAll(line)) continue;
        }
        const cmd = try arena.dupe(u8, line);
        out.appendAssumeCapacity(.{ .kind = .history, .text = cmd[head.len..], .display = cmd, .desc = "history" });
    }
    out.appendSliceAssumeCapacity(items[pinned..]);
    m.items = out.items;
}

/// Finds the row that a word from the history counts for.
/// "src/menu.zig" also counts for the folder "src/".
fn rowFor(by_text: *const std.StringHashMapUnmanaged(u32), word: []const u8) ?u32 {
    if (by_text.get(std.mem.trimEnd(u8, word, slashes))) |i| return i;
    var from: usize = 0;
    while (platform.findSlash(word, from)) |slash| : (from = slash + 1) {
        if (by_text.get(word[0..slash])) |i| return i;
    }
    return null;
}

test "history puts the last used on top" {
    var f = try Fixture.init();
    defer f.deinit();
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try h.record(.{ .cmd = "git commit -m wip", .cwd = "/x" });
    _ = try h.record(.{ .cmd = "git stash", .cwd = "/x" });
    _ = try h.record(.{ .cmd = "git push origin main", .cwd = "/x" });

    var m = try f.menu("git ");
    try applyHistory(f.arena(), &m, &h, "git ", .{});
    // Whole lines first (newest first), then sub-commands by last use.
    try expectTexts(m, &.{ "push origin main", "commit -m wip", "push", "stash", "commit", "status", "checkout", "add" });
    try testing.expectEqualStrings("git push origin main", m.items[0].display);
    try testing.expectEqualStrings("history", m.items[0].desc);

    // "git stash" from the history and the row "stash" are the same, so only show one.
    for (m.items[0..2]) |it| try testing.expect(!std.mem.eql(u8, it.text, "stash"));

    // The word being typed is replaced, so the text starts at that word.
    m = try f.menu("git pu");
    try applyHistory(f.arena(), &m, &h, "git pu", .{});
    try expectTexts(m, &.{ "push origin main", "push" });
    try testing.expectEqual(@as(usize, 2), m.token_len);
}

test "a sure guess stays above the history" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/feat/test123\n");
    try f.write(".git/config", "[remote \"origin\"]\n");
    try f.write(".git/refs/heads/main", "abc\n");
    try f.write(".git/refs/heads/feat/test123", "abc\n");
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try h.record(.{ .cmd = "git push origin main", .cwd = "/x" });

    var m = try f.menu("git push origin ");
    try applyHistory(f.arena(), &m, &h, "git push origin ", .{});
    try expectTexts(m, &.{ "feat/test123", "main" });
}

test "words typed before become rows" {
    var f = try Fixture.init();
    defer f.deinit();
    var h = History.init(testing.allocator);
    defer h.deinit();
    for ([_][]const u8{ "mytool alpha --fast", "mytool alpha --slow", "mytool beta", "mytool a;b", "mytool a;b" }) |cmd| {
        _ = try h.record(.{ .cmd = cmd, .cwd = "/x" });
    }

    // There's no spec for "mytool", so the rows come from the history.
    var m = try f.menu("mytool ");
    try testing.expect(m.open);
    try applyHistory(f.arena(), &m, &h, "mytool ", .{});
    var learned: usize = 0;
    for (m.items) |it| {
        if (it.kind != .learned) continue;
        learned += 1;
        // "beta" was only typed once, so it can be a typo.
        // "a;b" would change the command, so it's never a row.
        try testing.expectEqualStrings("alpha", it.text);
    }
    try testing.expectEqual(@as(usize, 1), learned);
}

test "a URL gets its next part from the history" {
    var f = try Fixture.init();
    defer f.deinit();
    var h = History.init(testing.allocator);
    defer h.deinit();
    for ([_][]const u8{
        "curl https://api.example.com/v1/users/42",
        "curl -s https://api.example.com/v1/orders",
        "open https://docs.example.com/guide",
        "curl https://api.example.com/v1/users/42",
    }) |cmd| _ = try h.record(.{ .cmd = cmd, .cwd = "/x" });
    const arena = f.arena();

    // It works after any tool, and the host used most is first.
    var m = try f.menu("mytool https://");
    try testing.expectEqualStrings("https://", m.url);
    try addUrls(arena, &m, &h, .{});
    try expectTexts(m, &.{ "https://api.example.com/", "https://docs.example.com/" });
    try testing.expectEqual(base.Kind.host, m.items[0].kind);
    try testing.expect(@import("../menu.zig").commonRest(&m, "https://") == null);

    // One row left, so it is also the grey text.
    m = try f.menu("curl -s https://api.");
    try addUrls(arena, &m, &h, .{});
    try expectTexts(m, &.{"https://api.example.com/"});
    try testing.expectEqualStrings("example.com/", @import("../menu.zig").commonRest(&m, "https://api.").?);

    // Then one folder at a time. The menu shows only the new part.
    m = try f.menu("curl https://api.example.com/v1/");
    try addUrls(arena, &m, &h, .{});
    try expectTexts(m, &.{ "https://api.example.com/v1/users/", "https://api.example.com/v1/orders" });
    try testing.expectEqualStrings("users/", m.items[0].display);
    try testing.expectEqual(base.Kind.folder, m.items[0].kind);
    try testing.expectEqualStrings("orders", m.items[1].display);
    try testing.expectEqual(base.Kind.file, m.items[1].kind);

    // "http" alone can be a file, a branch or "httpd", so no URL yet.
    try f.write("http-notes.txt", "");
    m = try f.menu("cat http");
    try testing.expectEqualStrings("", m.url);
    try expectTexts(m, &.{"http-notes.txt"});
    // With the ":" it is one.
    m = try f.menu("cat https:");
    try addUrls(arena, &m, &h, .{});
    try expectTexts(m, &.{ "https://api.example.com/", "https://docs.example.com/" });

    // Not a URL.
    try testing.expectEqualStrings("", (try f.menu("cat ht")).url);
    try testing.expectEqualStrings("", (try f.menu("cat httpd.conf")).url);
    try testing.expectEqualStrings("", (try f.menu("https://")).url);
}

test "no rows from the history where the names come from the project" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".git/HEAD", "ref: refs/heads/main\n");
    try f.write(".git/refs/heads/main", "abc\n");
    try f.write(".git/refs/heads/dev", "abc\n");
    var h = History.init(testing.allocator);
    defer h.deinit();
    // A branch of another repo.
    for (0..3) |_| _ = try h.record(.{ .cmd = "git checkout elsewhere", .cwd = "/x" });

    var m = try f.menu("git checkout ");
    try testing.expect(!m.open);
    try testing.expect(m.exact);
    try applyHistory(f.arena(), &m, &h, "git checkout ", .{});
    for (m.items) |it| try testing.expect(it.kind != .learned);
}

/// Fails every line with "gone" in it.
fn noGone(_: *anyopaque, line: []const u8) bool {
    return std.mem.indexOf(u8, line, "gone") == null;
}

test "a line that can not work here is not a row" {
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("src/main.zig", "x");
    var h = History.init(testing.allocator);
    defer h.deinit();
    _ = try h.record(.{ .cmd = "cd gone/deep", .cwd = "/x" });
    _ = try h.record(.{ .cmd = "cd src/menu", .cwd = "/x" });

    var unused: u8 = 0;
    var m = try f.menu("cd ");
    try applyHistory(f.arena(), &m, &h, "cd ", .{ .check = .{ .ctx = &unused, .func = noGone } });
    try expectTexts(m, &.{ "src/menu", "src/" });
}

test "lines that work here take the place of the ones that don't" {
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    var h = History.init(testing.allocator);
    defer h.deinit();
    // The newest lines are the heaviest, and none of them works here.
    for ([_][]const u8{ "make old", "make one", "make two", "make three", "make four", "make gone-a", "make gone-b", "make gone-c" }) |cmd| {
        _ = try h.record(.{ .cmd = cmd, .cwd = "/x" });
    }

    var unused: u8 = 0;
    var m = try f.menu("make ");
    try applyHistory(f.arena(), &m, &h, "make ", .{ .check = .{ .ctx = &unused, .func = noGone } });
    // Still only three whole lines.
    try expectTexts(m, &.{ "four", "three", "two" });
}

test "cd offers folders from somewhere else" {
    if (platform.is_windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("work-here/x", "x");
    try f.write("far/work-a/x", "x");
    try f.write("far/my work/x", "x");
    const arena = f.arena();

    // Needs two letters, and only works for "cd".
    try testing.expectEqualStrings("", (try f.menu("cd w")).jump);
    try testing.expectEqualStrings("", (try f.menu("cat wo")).jump);
    try testing.expectEqualStrings("", (try f.menu("cd ./wo")).jump);
    var m = try f.menu("cd wo");
    try testing.expectEqualStrings("wo", m.jump);

    const src: Sources = .{ .io = testing.io, .cwd = f.root, .home = f.root };
    try addJumps(arena, &m, src, &.{
        .{ .path = try std.fs.path.join(arena, &.{ f.root, "far", "work-a" }), .w = 3 },
        .{ .path = try std.fs.path.join(arena, &.{ f.root, "far", "my work" }), .w = 2 },
        // Doesn't exist any more.
        .{ .path = try std.fs.path.join(arena, &.{ f.root, "far", "work-gone" }), .w = 2 },
        // The current folder.
        .{ .path = f.root, .w = 1 },
        // Already a row, because it's in the current folder.
        .{ .path = try std.fs.path.join(arena, &.{ f.root, "work-here" }), .w = 1 },
    });
    try expectTexts(m, &.{ "work-here/", "~/far/work-a/", "~/far/my\\ work/" });
    try testing.expectEqual(.jump, m.items[1].kind);
    try testing.expectEqualStrings("work-a/", m.items[1].display);
    try testing.expectEqualStrings("~/far", m.items[1].desc);
}
