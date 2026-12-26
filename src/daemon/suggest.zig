//! Answer one key press: the grey text, the drop-down list and, when allowed, the model.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const daemon = @import("../daemon.zig");
const fscache = @import("../fscache.zig");
const history = @import("../history.zig");
const menu = @import("../menu.zig");
const sanitize = @import("../sanitize.zig");
const shell_words = @import("../menu/shell_words.zig");
const specs = @import("../specs.zig");
const wire = @import("../wire.zig");
const ai = @import("ai.zig");
const commit = @import("commit.zig");
const Checker = @import("check.zig").Checker;
const Daemon = daemon.Daemon;
const Conn = daemon.Conn;

/// The list shows at most this many bytes of a label or description.
const max_label = 80;
/// At most this many rows are folders from other places ("cd dje").
const max_jumps = 4;
/// The model is told about at most this many files in the folder.
const max_files_told = 30;

pub const Ghost = struct {
    text: []const u8 = "",
    source: []const u8 = "",
    /// The command is known, so the model has nothing to add.
    known: bool = false,
};

/// `expanded_esc` is the line with the shell alias written out ("gco " -> "git checkout ").
/// Empty when there is no alias. `session` is the name of the shell that asks.
/// `flags` are letters from the plugin:
///   p: it wants each row of the list as one field,
///   c: "cd name" can go to a folder that is not here (cdpath, or zoxide as "cd"),
///   b: the shell reads one answer only (Alt-G in bash). So the model is not asked,
///   s: the shell is bash.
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
    // Files that were read for this answer stay in memory until it is sent.
    var held: fscache.Held = .{};
    defer held.release();

    const cwd = try wire.unescape(arena, cwd_esc);
    const buffer = try wire.unescape(arena, buffer_esc);
    const expanded = if (expanded_esc.len > 0) try wire.unescape(arena, expanded_esc) else buffer;
    const src: menu.Sources = .{ .io = io, .cwd = cwd, .home = d.paths.home, .cache = &d.fs, .held = &held };

    var ghost: Ghost = .{};
    var list: menu.Menu = .{};
    if (d.cfg.suggest_enabled) {
        var checker: Checker = .{ .arena = arena, .src = src, .cd_anywhere = std.mem.indexOfScalar(u8, flags, 'c') != null };
        if (expanded.ptr != buffer.ptr) checker.setAlias(buffer, expanded);
        var q: history.Query = .{ .cwd = cwd, .root = conn.rootFor(cwd), .check = checker.check() };
        if (buffer.len == 0) {
            // An empty line: what does the user usually run after the last command?
            if (d.cfg.suggest_next) {
                d.history_mutex.lockUncancelable(io);
                defer d.history_mutex.unlock(io);
                q.prev = d.sessions.last(session, d.history.epoch);
                if (d.history.next(q)) |cmd| ghost = .{ .text = try arena.dupe(u8, cmd), .source = "next" };
            }
            // The model is not asked about an empty line.
            ghost.known = true;
        } else {
            const spec = specs.complete(expanded);
            ghost.known = spec.hint_count > 0;
            // The list reads the disk, so it is built before the history is locked.
            if (d.cfg.hints) list = try buildMenu(d, arena, src, expanded);
            var spots: [max_jumps]history.Spot = undefined;
            var n_spots: usize = 0;
            {
                d.history_mutex.lockUncancelable(io);
                defer d.history_mutex.unlock(io);
                q.prev = d.sessions.last(session, d.history.epoch);
                if (d.history.predict(buffer, q)) |rest| ghost = .{ .text = try arena.dupe(u8, rest), .source = "history", .known = ghost.known };
                // A new line can be an old one with one word changed. Then it ends the same way.
                if (ghost.text.len == 0) {
                    if (try d.history.reuse(arena, buffer, q)) |rest| ghost = .{ .text = try arena.dupe(u8, rest), .source = "reuse", .known = ghost.known };
                }
                if (d.cfg.hints) {
                    // What the user ran before goes on top.
                    try menu.applyHistory(arena, &list, &d.history, buffer, q);
                    if (list.jump.len > 0) n_spots = d.history.jump(list.jump, &spots);
                    // Copies: the history can change once its lock is let go.
                    for (spots[0..n_spots]) |*spot| spot.path = try arena.dupe(u8, spot.path);
                }
            }
            if (n_spots > 0) try menu.addJumps(arena, &list, src, spots[0..n_spots]);

            if (ghost.text.len == 0 and spec.ghost.len > 0) ghost = .{ .text = spec.ghost, .source = "spec", .known = ghost.known };
            // A sure guess, like the current branch after "git push origin", is also the grey text.
            if (ghost.text.len == 0 and list.strong) {
                const first = list.items[0].text;
                if (first.len > list.token_len) ghost = .{ .text = first[list.token_len..], .source = "smart", .known = ghost.known };
            }
            // All rows go on the same way: "cat REA" can only be "README.md".
            if (ghost.text.len == 0 and list.token_len <= buffer.len) {
                if (menu.commonRest(&list, buffer[buffer.len - list.token_len ..])) |rest| ghost = .{ .text = rest, .source = "menu", .known = ghost.known };
            }
        }
    }

    // A commit message is new each time: the history can not know it.
    // A model on this Mac reads the changes and writes it.
    const commit_spot = if (wantsModel(d, buffer, flags)) commitSpot(d, buffer, expanded) else null;
    if (commit_spot != null) {
        ghost = .{};
    } else if (d.aiAllowed()) |p| {
        // The history would bring an old message along. Stop the grey text before it.
        const ahead = try commit.cutOldMessage(p, arena, expanded, ghost.text);
        ghost.text = ahead.ghost;
        // The user is on the way to a commit message. Have it ready when they get there.
        // Not with "b": bash never asks for it.
        if (ahead.all) |all| if (std.mem.indexOfScalar(u8, flags, 'b') == null) conn.ai.prepare(conn, p, cwd, all);
    }

    // Nothing from the history or the list: the model may know. First what it said before.
    const provider = if (ghost.text.len == 0 and !ghost.known and wantsModel(d, buffer, flags)) d.aiAllowed() else null;
    if (provider != null) {
        if (conn.ai.reuse(conn, arena, buffer)) |rest| ghost = .{ .text = rest, .source = "ai" };
    }

    conn.sendLine(try reply(arena, seq, ghost, list, std.mem.indexOfScalar(u8, flags, 'p') != null));

    _ = d.requests.fetchAdd(1, .monotonic);
    const elapsed = t0.untilNow(io, .awake).toNanoseconds();
    _ = d.total_ns.fetchAdd(@intCast(@max(elapsed, 0)), .monotonic);

    // A new line makes the old model request useless, also when this one needs no model.
    var job: ?*ai.Job = null;
    if (provider) |p| {
        if (ghost.text.len == 0) {
            // A model on this Mac may also know what is in the folder. A cloud model is not told.
            // For a commit message it reads the changes, not the folder.
            const around = if (p.isLocal() and commit_spot == null) try aroundText(arena, src) else "";
            job = try ai.Job.create(conn, p, seq, buffer, cwd, around);
            job.?.commit = commit_spot;
            if (std.mem.indexOfScalar(u8, flags, 's') != null) job.?.shell = .bash;
            if (commit_spot) |spot| job.?.now = d.ready.soon(io, cwd, spot.all, buffer[buffer.len - spot.typed_len ..]);
        }
    }
    conn.ai.set(conn, job);
}

/// The spot in a commit message, when the model may read the changes for it.
fn commitSpot(d: *const Daemon, buffer: []const u8, expanded: []const u8) ?commit.Spot {
    const provider = d.aiAllowed() orelse return null;
    return commit.spotFor(provider, buffer, expanded);
}

fn wantsModel(d: *const Daemon, buffer: []const u8, flags: []const u8) bool {
    // "n": this is not the first line of the command. The lines before it are not known here,
    // so a quote that is still open can not be seen. Text from a model could leave that quote.
    // "b": nobody reads a late answer.
    if (std.mem.indexOfAny(u8, flags, "nb") != null) return false;
    if (buffer.len < d.cfg.min_chars or buffer.len > 400) return false;
    return std.mem.indexOfScalar(u8, buffer, '\n') == null;
}

/// Goes between the parts of a row when a row is one field.
/// No part can have it: `wire.escape` drops such bytes.
const row_sep = 0x02;

/// The answer line: s, seq, ghost, source, the row format, then the list.
pub fn reply(arena: Allocator, seq: u64, ghost: Ghost, list: menu.Menu, joined: bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "s\t{d}", .{seq});
    try wire.field(arena, &out, ghost.text);
    try wire.field(arena, &out, ghost.source);
    // "p": one field per row. Empty: four fields per row, for a plugin from before.
    try wire.field(arena, &out, if (joined) "p" else "");
    if (list.items.len == 0) return out.items;

    // The list: the word length, then kind, text, label and description per row.
    try out.print(arena, "\t{d}", .{list.token_len});
    for (list.items) |item| {
        const parts = [_][]const u8{ item.text, sanitize.cut(item.display, max_label), sanitize.cut(item.desc, max_label) };
        if (joined) {
            // zsh is slow with many small fields. One field per row is much less work for it.
            try out.appendSlice(arena, &.{ '\t', @backingInt(item.kind) });
            for (parts) |part| {
                try out.append(arena, row_sep);
                try wire.escape(arena, &out, part);
            }
        } else {
            try wire.field(arena, &out, &.{@backingInt(item.kind)});
            for (parts) |part| try wire.field(arena, &out, part);
        }
    }
    return out.items;
}

/// Collect the rows for a line from the disk and the known commands.
/// `expanded` is the line with the alias written out.
fn buildMenu(d: *Daemon, arena: Allocator, src_in: menu.Sources, expanded: []const u8) Allocator.Error!menu.Menu {
    const io = d.io;
    var src = src_in;
    if (menu.needsGitStatus(specs.commands, expanded)) {
        src.git_status = d.git.get(d.gpa, arena, io, src.cwd);
    } else if (expanded.len <= 8 and std.mem.startsWith(u8, expanded, "git ")) {
        // "git add " may come next. Let git start now, so its answer is there by then.
        d.git.warm(d.gpa, io, src.cwd);
    }
    // Only the command name needs the PATH list.
    if (specs.context(expanded).where != .command) return menu.build(arena, src, expanded);
    d.commands_mutex.lockUncancelable(io);
    defer d.commands_mutex.unlock(io);
    src.commands = d.commandNames();
    return menu.build(arena, src, expanded);
}

/// What is around the user, as lines for the model: the git branch and the files in the folder.
/// Anyone can make these names: a clone, an archive. A name is data, not a wish to the model.
/// So only plain names are told: no spaces, no quotes, no shell characters.
fn aroundText(arena: Allocator, src: menu.Sources) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const branch = try menu.currentBranch(arena, src);
    if (branch.len <= 80 and menu.isSafeRef(branch)) try out.print(arena, "Git branch: {s}\n", .{branch});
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
