//! Answers one key press: the grey text, the menu, and the model when it's allowed.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const daemon = @import("../daemon.zig");
const fscache = @import("../fscache.zig");
const history = @import("../history.zig");
const menu = @import("../menu.zig");
const platform = @import("../platform.zig");
const sanitize = @import("../sanitize.zig");
const shell_words = @import("../shell_words.zig");
const specs = @import("../specs.zig");
const wire = @import("../wire.zig");
const ai = @import("ai.zig");
const branch = @import("branch.zig");
const tab = @import("tab.zig");
const commit = @import("commit.zig");
const learn = @import("learn.zig");
const Checker = @import("check.zig").Checker;
const Source = @import("../stats.zig").Source;
const Daemon = daemon.Daemon;
const Conn = daemon.Conn;

/// Max bytes of a label or description in the menu.
const max_label = 80;
/// Max rows for folders in other places ("cd dje").
const max_jumps = 4;
/// Max file names we tell the model.
const max_files_told = 30;

pub const Ghost = struct {
    text: []const u8 = "",
    /// Null when there's no text.
    source: ?Source = null,
    /// The command is known, so the model has nothing to add.
    known: bool = false,
};

/// `expanded_esc` is the line with the alias replaced ("gco " -> "git checkout "),
/// or empty without an alias. `session` is the name of the shell.
/// `flags` are letters from the plugin:
///   p: send each menu row as one field
///   t: the plugin knows the setting for Tab
///   c: "cd name" can go to a folder that isn't here (cdpath, or zoxide as "cd")
///   b: the shell reads only one answer (Alt-G in bash), so don't ask the model
///   n: not the first line of the command
///   s: the shell is bash
///   k: the line is one word, and the shell knows it as an alias, a function or a builtin
///   h: the shell wants to know when macOS doesn't let us open a folder
pub fn onSuggest(
    conn: *Conn,
    seq_text: []const u8,
    cwd_esc: []const u8,
    buffer_esc: []const u8,
    expanded_esc: []const u8,
    session: []const u8,
    flags: []const u8,
) error{OutOfMemory}!void {
    const d = conn.d;
    const io = d.io;
    const t0 = Io.Clock.awake.now(io);

    const seq = std.fmt.parseInt(u64, seq_text, 10) catch return;
    var arena_state = std.heap.ArenaAllocator.init(d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Keeps cached files alive until the answer is sent.
    var held: fscache.Held = .{};
    defer held.release();

    const cwd = try wire.unescape(arena, cwd_esc);
    const buffer = try wire.unescape(arena, buffer_esc);
    const expanded = if (expanded_esc.len > 0) try wire.unescape(arena, expanded_esc) else buffer;
    var repo_memo: menu.RepoMemo = .{};
    const src: menu.Sources = .{ .io = io, .cwd = cwd, .home = d.paths.home, .cache = &d.fs, .held = &held, .repo_memo = &repo_memo };

    var ghost: Ghost = .{};
    var list: menu.Menu = .{};
    // The branches that exist don't fit a new name, so no menu there.
    const hints = d.cfg.hints and branch.find(expanded) == null;
    if (d.cfg.suggest_enabled) {
        var checker: Checker = .{ .arena = arena, .src = src, .cd_anywhere = std.mem.indexOfScalar(u8, flags, 'c') != null };
        if (expanded.ptr != buffer.ptr) checker.setAlias(buffer, expanded);
        var q: history.Query = .{ .cwd = cwd, .root = conn.rootFor(cwd), .check = checker.check() };
        if (buffer.len == 0) {
            // On an empty line, suggest what usually comes after the last command.
            if (d.cfg.suggest_next) {
                d.history_mutex.lockUncancelable(io);
                defer d.history_mutex.unlock(io);
                q.prev = d.sessions.last(session, d.history.epoch);
                if (d.history.next(q)) |cmd| ghost = .{ .text = try arena.dupe(u8, cmd), .source = .next };
            }
            // Don't ask the model about an empty line.
            ghost.known = true;
        } else {
            const spec = specs.complete(expanded);
            ghost.known = spec.matches > 0;
            // The menu reads the disk, so build it before we lock the history.
            if (hints) list = try buildMenu(d, arena, src, expanded);
            var spots: [max_jumps]history.Spot = undefined;
            var n_spots: usize = 0;
            {
                d.history_mutex.lockUncancelable(io);
                defer d.history_mutex.unlock(io);
                q.prev = d.sessions.last(session, d.history.epoch);
                if (d.history.predict(buffer, q)) |rest| ghost = .{ .text = try arena.dupe(u8, rest), .source = .history, .known = ghost.known };
                // Maybe it's an old line with one word changed. Then it ends the same way.
                if (ghost.text.len == 0) {
                    if (try d.history.reuse(arena, buffer, q)) |rest| ghost = .{ .text = try arena.dupe(u8, rest), .source = .reuse, .known = ghost.known };
                }
                if (hints) {
                    if (list.url.len > 0) try menu.addUrls(arena, &list, &d.history, q);
                    // What the user ran before goes on top.
                    try menu.applyHistory(arena, &list, &d.history, buffer, q);
                    if (list.jump.len > 0) n_spots = d.history.jump(list.jump, &spots);
                    // Copy them, the history can change after we unlock it.
                    for (spots[0..n_spots]) |*spot| spot.path = try arena.dupe(u8, spot.path);
                }
            }
            if (n_spots > 0) try menu.addJumps(arena, &list, src, spots[0..n_spots]);

            if (ghost.text.len == 0 and spec.ghost.len > 0) ghost = .{ .text = spec.ghost, .source = .spec, .known = ghost.known };
            // A sure guess is also the grey text, like the current branch after "git push origin".
            if (ghost.text.len == 0 and list.strong) {
                const first = list.items[0].text;
                if (first.len > list.token_len) ghost = .{ .text = first[list.token_len..], .source = .smart, .known = ghost.known };
            }
            // All rows continue the same way: "cat REA" can only be "README.md".
            if (ghost.text.len == 0 and list.token_len <= buffer.len) {
                if (menu.commonRest(&list, buffer[buffer.len - list.token_len ..])) |rest| ghost = .{ .text = rest, .source = .menu, .known = ghost.known };
            }
        }
    }

    if (std.mem.indexOfScalar(u8, flags, 'k') != null) list.whole = true;

    // The changes are the user's code, so a cloud only gets them if you turned that on.
    const reader = if (d.aiAllowed()) |p| (if (d.cfg.seesChanges(p)) p else null) else null;
    // The history can't know a new commit message, so the model writes it.
    const asks = reader != null and wantsModel(d, buffer, flags);
    const commit_spot = if (asks) commit.spotFor(buffer, expanded) else null;
    const branch_spot = if (asks) branch.spotFor(buffer, expanded) else null;
    if (commit_spot != null or branch_spot != null) {
        ghost = .{};
    } else if (reader) |p| {
        // The history has an old message here, so stop the grey text before it.
        const ahead = try commit.cutOldMessage(arena, expanded, ghost.text);
        ghost.text = try branch.cutOldName(arena, expanded, ahead.ghost);
        // A commit message comes next, so write it now.
        // Not with "b", because Alt-G never asks for it.
        // And not with a cloud: it gets the changes only when you're at the message.
        if (ahead.all) |all| if (p.isLocal() and std.mem.indexOfScalar(u8, flags, 'b') == null) conn.ai.prepare(conn, p, cwd, all);
    }

    // Nothing from the history or the menu, so try the model. Check its last answer first.
    const provider = if (ghost.text.len == 0 and !ghost.known and wantsModel(d, buffer, flags)) d.aiAllowed() else null;
    if (provider != null) {
        if (conn.ai.reuse(conn, arena, buffer)) |rest| ghost = .{ .text = rest, .source = .ai };
    }

    const format: Format = if (std.mem.indexOfScalar(u8, flags, 'p') == null)
        .old
    else if (std.mem.indexOfScalar(u8, flags, 't') == null)
        .rows
    else switch (d.cfg.tab) {
        .shell => .rows,
        .suggest => .rows_tab,
        .word => .{ .rows_word = try tab.text(arena, buffer, ghost.text, ghost.source == .menu, list) },
    };
    conn.sendLine(try reply(arena, seq, ghost, list, format));
    // Tell the shell which folder macOS refused, it restarts us if it can open it itself.
    if (held.denied.len > 0 and std.mem.indexOfScalar(u8, flags, 'h') != null and
        !shell_words.hasControl(held.denied) and std.mem.indexOfScalar(u8, held.denied, '\\') == null)
    {
        conn.sendLine(try std.fmt.allocPrint(arena, "x\t{s}", .{held.denied}));
    }

    _ = d.requests.fetchAdd(1, .monotonic);
    const elapsed = t0.untilNow(io, .awake).toNanoseconds();
    _ = d.total_ns.fetchAdd(@intCast(@max(elapsed, 0)), .monotonic);

    // A new line makes the old request useless, even if this one doesn't need the model.
    var job: ?*ai.Job = null;
    if (provider) |p| {
        if (ghost.text.len == 0) {
            // A local model also gets the file names of the folder, a cloud model doesn't.
            // For a commit message or a branch name it reads the changes instead.
            const around = if (p.isLocal() and commit_spot == null and branch_spot == null) try aroundText(arena, src) else "";
            job = try ai.Job.create(conn, p, seq, buffer, cwd, around);
            job.?.commit = commit_spot;
            job.?.branch = branch_spot;
            if (!platform.is_windows and std.mem.indexOfScalar(u8, flags, 's') != null) job.?.shell = .bash;
            if (commit_spot) |spot| job.?.now = d.ready.soon(io, cwd, spot.all, buffer[buffer.len - spot.typed_len ..]);
        }
    }
    conn.ai.set(conn, job);
}

fn wantsModel(d: *const Daemon, buffer: []const u8, flags: []const u8) bool {
    // "n": not the first line of the command. We don't have the lines before it, so we
    // can't see if a quote is still open, and text from a model could close it.
    // "b": nobody reads a late answer.
    if (std.mem.indexOfAny(u8, flags, "nb") != null) return false;
    if (buffer.len < d.cfg.min_chars or buffer.len > 400) return false;
    return std.mem.indexOfScalar(u8, buffer, '\n') == null;
}

/// How the plugin wants the menu.
pub const Format = union(enum) {
    /// Four fields per row, for older plugins.
    old,
    /// One field per row.
    rows,
    /// The same, and Tab takes a suggestion without a picked row.
    rows_tab,
    /// The same, and this is what Tab adds to the line.
    rows_word: []const u8,
};

/// The answer line: s, seq, ghost, source, the row format, then the menu.
pub fn reply(arena: Allocator, seq: u64, ghost: Ghost, list: menu.Menu, format: Format) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "s\t{d}", .{seq});
    try wire.field(arena, &out, ghost.text);
    try wire.field(arena, &out, if (ghost.source) |source| @tagName(source) else "");
    try wire.field(arena, &out, switch (format) {
        .old => "",
        .rows => "p",
        .rows_tab => "pt",
        .rows_word => |add| try std.mem.concat(arena, u8, &.{ "pw", add }),
    });
    if (list.items.len == 0) return out.items;

    // The menu: the word length, then kind, text, label and description per row.
    try out.print(arena, "\t{d}", .{list.token_len});
    for (list.items) |item| {
        const parts = [_][]const u8{ item.text, sanitize.cut(item.display, max_label), sanitize.cut(item.desc, max_label) };
        if (format != .old) {
            // zsh is slow with many small fields, so one field per row is much faster.
            try out.appendSlice(arena, &.{ '\t', @backingInt(item.kind) });
            for (parts) |part| {
                try out.append(arena, wire.row_sep);
                try wire.escape(arena, &out, part);
            }
        } else {
            try wire.field(arena, &out, &.{@backingInt(item.kind)});
            for (parts) |part| try wire.field(arena, &out, part);
        }
    }
    return out.items;
}

/// `expanded` is the line with the alias replaced.
fn buildMenu(d: *Daemon, arena: Allocator, src_in: menu.Sources, expanded: []const u8) Allocator.Error!menu.Menu {
    const io = d.io;
    var src = src_in;
    if (menu.needsGitStatus(specs.commands, expanded)) {
        src.git_status = d.git.get(d.gpa, arena, io, src.cwd);
    } else if (expanded.len <= 8 and std.mem.startsWith(u8, expanded, "git ") and menu.mayShowChanged(std.mem.trim(u8, expanded[4..], " "))) {
        // "git add " may come next, so start git now. Not for "git push".
        d.git.warm(d.gpa, io, src.cwd);
    }
    // A tool without a spec can have one that we read from its help text.
    if (try learn.specFor(arena, d, src, expanded)) |list| {
        src.spec_list = list;
        src.learned = true;
    }
    // Only the command name needs the PATH list.
    if (specs.context(expanded).where != .command) return menu.build(arena, src, expanded);
    d.commands_mutex.lockUncancelable(io);
    defer d.commands_mutex.unlock(io);
    src.commands = d.commandNames();
    return menu.build(arena, src, expanded);
}

/// The git branch and the file names, as lines for the model.
/// Anyone can write these names, for example in a clone, and they could try to talk to the
/// model. So we only pass plain ones, without spaces, quotes or shell characters.
fn aroundText(arena: Allocator, src: menu.Sources) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const current = try menu.currentBranch(arena, src);
    if (current.len <= 80 and menu.isSafeRef(current)) try out.print(arena, "Git branch: {s}\n", .{current});
    const entries = src.list(arena, src.cwd) orelse return out.items;
    var told: usize = 0;
    for (entries) |entry| {
        if (entry.name[0] == '.' or entry.name.len > 60) continue;
        if (!shell_words.isSafe(entry.name) or shell_words.hasControl(entry.name)) continue;
        if (told == max_files_told) break;
        try out.appendSlice(arena, if (told == 0) "Files here: " else " ");
        try out.appendSlice(arena, entry.name);
        if (entry.is_dir) try out.append(arena, '/');
        told += 1;
    }
    if (told > 0) try out.append(arena, '\n');
    return out.items;
}

test "the answer line, for a plugin of today and one from before" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var items = [_]menu.Item{
        .{ .kind = .file, .text = "my\\ file", .display = "my file" },
        // A control character in a name must not split the row.
        .{ .kind = .folder, .text = "src/", .desc = "fol\x02der" },
    };
    const list: menu.Menu = .{ .items = &items, .token_len = 2 };
    const ghost: Ghost = .{ .text = " file", .source = .menu };

    // The old format: four fields per row.
    try testing.expectEqualStrings(
        "s\t7\t file\tmenu\t\t2\tF\tmy\\\\ file\tmy file\t\td\tsrc/\t\tfolder",
        try reply(arena, 7, ghost, list, .old),
    );
    // The new format: one field per row.
    try testing.expectEqualStrings(
        "s\t7\t file\tmenu\tp\t2\tF\x02my\\\\ file\x02my file\x02\td\x02src/\x02\x02folder",
        try reply(arena, 7, ghost, list, .rows),
    );
    // Tab takes a suggestion. An answer without rows says it too.
    try testing.expectEqualStrings("s\t7\t file\tmenu\tpt", try reply(arena, 7, ghost, .{}, .rows_tab));
    // What Tab adds comes right after the letters.
    try testing.expectEqualStrings("s\t7\t file\tmenu\tpw ", try reply(arena, 7, ghost, .{}, .{ .rows_word = " " }));
    // No rows: the line ends after the format.
    try testing.expectEqualStrings("s\t7\t file\tmenu\tp", try reply(arena, 7, ghost, .{}, .rows));
    try testing.expectEqualStrings("s\t7\t\t\t", try reply(arena, 7, .{}, .{}, .old));
}
