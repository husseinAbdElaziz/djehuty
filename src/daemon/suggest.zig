//! Answer one key press: the grey text, the drop-down list and, when allowed, the model.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const daemon = @import("../daemon.zig");
const llm = @import("../llm.zig");
const menu = @import("../menu.zig");
const prompt = @import("../prompt.zig");
const sanitize = @import("../sanitize.zig");
const specs = @import("../specs.zig");
const wire = @import("../wire.zig");
const Daemon = daemon.Daemon;
const Conn = daemon.Conn;

/// The list shows at most this many bytes of a label or description.
const max_label = 80;
/// The PATH list is read again after this many seconds.
const commands_keep_s = 60;

const Ghost = struct {
    text: []const u8 = "",
    source: []const u8 = "",
    /// The command is known, so the model has nothing to add.
    known: bool = false,
};

/// `expanded_esc` is the line with the shell alias written out ("gco " -> "git checkout ").
/// Empty when there is no alias.
pub fn onSuggest(conn: *Conn, seq_text: []const u8, cwd_esc: []const u8, buffer_esc: []const u8, expanded_esc: []const u8) error{OutOfMemory}!void {
    const d = conn.d;
    const io = d.io;
    const t0 = Io.Clock.awake.now(io);

    // A newer line makes the old model request useless.
    conn.dropAi();

    const seq = std.fmt.parseInt(u64, seq_text, 10) catch return;
    var arena_state = std.heap.ArenaAllocator.init(d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cwd = try wire.unescape(arena, cwd_esc);
    const buffer = try wire.unescape(arena, buffer_esc);
    const expanded = if (expanded_esc.len > 0) try wire.unescape(arena, expanded_esc) else buffer;

    var ghost: Ghost = .{};
    var list: menu.Menu = .{};
    if (d.cfg.suggest_enabled and buffer.len > 0) {
        ghost = ghostFor(d, arena, cwd, buffer, expanded);
        if (d.cfg.hints) list = try buildMenu(d, arena, cwd, buffer, expanded);
        // A sure guess, like the current branch after "git push origin", is also the grey text.
        if (ghost.text.len == 0 and list.strong) {
            const first = list.items[0].text;
            if (first.len > list.token_len) ghost = .{ .text = first[list.token_len..], .source = "smart", .known = ghost.known };
        }
    }

    conn.sendLine(try reply(arena, seq, ghost, list));

    _ = d.requests.fetchAdd(1, .monotonic);
    const elapsed = t0.untilNow(io, .awake).toNanoseconds();
    _ = d.total_ns.fetchAdd(@intCast(@max(elapsed, 0)), .monotonic);

    // Nothing from history or specs: ask the model, if that is allowed.
    if (ghost.text.len > 0 or ghost.known) return;
    if (buffer.len < d.cfg.min_chars or buffer.len > 400) return;
    if (std.mem.indexOfScalar(u8, buffer, '\n') != null) return;
    const provider = d.aiAllowed() orelse return;
    try startAi(conn, provider, seq, buffer, cwd);
}

/// The grey text after the cursor: from the history first, then from the known commands.
fn ghostFor(d: *Daemon, arena: Allocator, cwd: []const u8, buffer: []const u8, expanded: []const u8) Ghost {
    const spec = specs.complete(expanded);
    const known = spec.hint_count > 0;
    {
        d.history_mutex.lockUncancelable(d.io);
        defer d.history_mutex.unlock(d.io);
        if (d.history.suggest(buffer, cwd)) |cmd| {
            const rest = cmd[buffer.len..];
            // Only the first line. A ghost over many lines is hard to read.
            const one = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
            if (arena.dupe(u8, one)) |text| {
                if (text.len > 0) return .{ .text = text, .source = "history", .known = known };
            } else |_| {}
        }
    }
    if (spec.ghost.len > 0) return .{ .text = spec.ghost, .source = "spec", .known = known };
    return .{ .known = known };
}

/// The answer line: s, seq, ghost, source, an empty field, then the list.
fn reply(arena: Allocator, seq: u64, ghost: Ghost, list: menu.Menu) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "s\t{d}", .{seq});
    try wire.field(arena, &out, ghost.text);
    try wire.field(arena, &out, ghost.source);
    // This field was a ready-made hint text. The list after it replaced it.
    try wire.field(arena, &out, "");
    if (list.items.len == 0) return out.items;

    // The list: the word length, then kind, text, label and description per row.
    try out.print(arena, "\t{d}", .{list.token_len});
    for (list.items) |item| {
        try wire.field(arena, &out, &.{@backingInt(item.kind)});
        try wire.field(arena, &out, item.text);
        try wire.field(arena, &out, sanitize.cut(item.display, max_label));
        try wire.field(arena, &out, sanitize.cut(item.desc, max_label));
    }
    return out.items;
}

/// Collect the drop-down list for a line. `buffer` is what the user typed,
/// `expanded` is the same with the alias written out.
fn buildMenu(d: *Daemon, arena: Allocator, cwd: []const u8, buffer: []const u8, expanded: []const u8) Allocator.Error!menu.Menu {
    const io = d.io;
    var src: menu.Sources = .{ .io = io, .cwd = cwd, .home = d.paths.home };
    if (menu.needsGitStatus(specs.commands, expanded)) src.git_status = d.git.get(d.gpa, arena, io, cwd);

    var m = blk: {
        // Only the command name needs the PATH list.
        if (specs.context(expanded).where != .command) break :blk try menu.build(arena, src, expanded);
        d.commands_mutex.lockUncancelable(io);
        defer d.commands_mutex.unlock(io);
        const stale = if (d.commands_loaded) |t| t.untilNow(io, .awake).toSeconds() > commands_keep_s else true;
        if (stale) {
            d.commands.load(d.gpa, io, d.env.get("PATH") orelse "") catch {};
            d.commands_loaded = Io.Clock.awake.now(io);
        }
        src.commands = d.commands.names;
        break :blk try menu.build(arena, src, expanded);
    };

    // What the user ran before goes on top.
    d.history_mutex.lockUncancelable(io);
    defer d.history_mutex.unlock(io);
    try menu.applyHistory(arena, &m, &d.history, buffer);
    return m;
}

// ---------------------------------------------------------------- model

const AiJob = struct {
    conn: *Conn,
    provider: *const config.Provider,
    seq: u64,
    buffer: []u8,
    cwd: []u8,

    fn destroy(self: *AiJob, gpa: Allocator) void {
        gpa.free(self.buffer);
        gpa.free(self.cwd);
        gpa.destroy(self);
    }
};

fn startAi(conn: *Conn, provider: *const config.Provider, seq: u64, buffer: []const u8, cwd: []const u8) Allocator.Error!void {
    const gpa = conn.d.gpa;
    const job = try gpa.create(AiJob);
    job.* = .{ .conn = conn, .provider = provider, .seq = seq, .buffer = &.{}, .cwd = &.{} };
    errdefer job.destroy(gpa);
    job.buffer = try gpa.dupe(u8, buffer);
    job.cwd = try gpa.dupe(u8, cwd);
    conn.ai = conn.d.io.concurrent(aiTask, .{job}) catch return job.destroy(gpa);
}

fn aiTask(job: *AiJob) void {
    const d = job.conn.d;
    const io = d.io;
    defer job.destroy(d.gpa);

    // Wait until the user stops typing. A new key cancels this task.
    io.sleep(.fromMilliseconds(d.cfg.debounce_ms), .awake) catch return;

    var arena_state = std.heap.ArenaAllocator.init(d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The last commands give the model some context. Copy them: the history can change.
    var recent: [5][]const u8 = undefined;
    const n = blk: {
        d.history_mutex.lock(io) catch return;
        defer d.history_mutex.unlock(io);
        const n = d.history.recent(&recent);
        for (recent[0..n]) |*cmd| cmd.* = arena.dupe(u8, cmd.*) catch return;
        break :blk n;
    };

    const user = prompt.userSuggest(arena, job.buffer, job.cwd, recent[0..n]) catch return;
    var collector: llm.Collector = .{ .gpa = d.gpa, .limit = 2048 };
    defer collector.deinit();
    var diag: llm.Diag = .{};
    d.engine.generate(job.provider, .{
        .system = prompt.system_suggest,
        .messages = &.{.{ .role = .user, .content = user }},
        .max_tokens = 60,
        .fast = true,
        .start_timeout_ms = 8_000,
    }, collector.sink(), &diag) catch return;

    const suffix = prompt.suffixFor(job.buffer, collector.list.items) orelse return;
    var out: std.ArrayList(u8) = .empty;
    out.print(arena, "a\t{d}", .{job.seq}) catch return;
    wire.field(arena, &out, suffix) catch return;
    job.conn.sendLine(out.items);
}
