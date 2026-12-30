//! The model part of one connection.
//! The model is slow and uses battery, so we only ask it when the user stops typing.
//! One task per connection waits for that. A key press wakes it up and doesn't start a new one.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const daemon = @import("../daemon.zig");
const llm = @import("../llm.zig");
const menu = @import("../menu.zig");
const notes = @import("../notes.zig");
const prompt = @import("../prompt.zig");
const platform = @import("../platform.zig");
const Shell = @import("../shell.zig").Shell;
const wire = @import("../wire.zig");
const branch = @import("branch.zig");
const tab = @import("tab.zig");
const commit = @import("commit.zig");
const Conn = daemon.Conn;
const Daemon = daemon.Daemon;

pub const Job = struct {
    conn: *Conn,
    provider: *const config.Provider,
    seq: u64,
    buffer: []u8,
    cwd: []u8,
    /// Prompt lines about the folder. Only for a local model.
    around: []u8,
    /// Set when the line is a commit message. The model then reads the changes.
    commit: ?commit.Spot = null,
    /// Set when the line is the name of a new branch. It comes from the changes too.
    branch: ?branch.Spot = null,
    shell: Shell = if (platform.is_windows) .powershell else .zsh,
    /// The answer is ready or on its way, so don't wait for a pause.
    now: bool = false,

    pub fn create(
        conn: *Conn,
        provider: *const config.Provider,
        seq: u64,
        buffer: []const u8,
        cwd: []const u8,
        around: []const u8,
    ) Allocator.Error!*Job {
        const gpa = conn.d.gpa;
        const job = try gpa.create(Job);
        job.* = .{ .conn = conn, .provider = provider, .seq = seq, .buffer = &.{}, .cwd = &.{}, .around = &.{} };
        errdefer job.destroy();
        job.buffer = try gpa.dupe(u8, buffer);
        job.cwd = try gpa.dupe(u8, cwd);
        job.around = try gpa.dupe(u8, around);
        return job;
    }

    pub fn destroy(self: *Job) void {
        const gpa = self.conn.d.gpa;
        gpa.free(self.buffer);
        gpa.free(self.cwd);
        gpa.free(self.around);
        gpa.destroy(self);
    }
};

pub const Ai = struct {
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    /// The line that waits for the model. Null when the newest line needs none.
    want: ?*Job = null,
    /// The task that waits for the user to stop typing.
    waiter: ?Io.Future(void) = null,
    /// The model request that's running now.
    call: ?Io.Future(void) = null,
    /// The last full line from the model. If the user types along with it we don't ask again.
    last: []u8 = &.{},
    /// We already wrote a commit message ahead for this prompt.
    prepared: bool = false,

    /// Called on every key press. `job` is null when the line doesn't need the model.
    pub fn set(self: *Ai, conn: *Conn, job: ?*Job) void {
        // We never asked a model here, and don't need one now.
        if (job == null and self.waiter == null) return;
        const io = conn.d.io;
        var running: ?Io.Future(void) = null;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.want) |old| old.destroy();
            self.want = job;
            running = self.call;
            self.call = null;
            self.changed.signal(io);
        }
        // A newer line makes the running request useless.
        if (running) |fut| conn.reap(fut);
        if (self.waiter == null) self.waiter = io.concurrent(wait, .{ self, conn }) catch null;
    }

    /// The grey text leads to a commit message, so write the subject now.
    /// Then it's ready when the user gets there.
    pub fn prepare(self: *Ai, conn: *Conn, provider: *const config.Provider, cwd: []const u8, all: bool) void {
        if (self.prepared) return;
        self.prepared = true;
        const d = conn.d;
        const copy = d.gpa.dupe(u8, cwd) catch return;
        // Not a task of this connection, so the next key press doesn't stop it.
        d.group.concurrent(d.io, writeAhead, .{ d, provider, copy, all }) catch d.gpa.free(copy);
    }

    /// What's left of the last answer, when the user is typing along with it.
    pub fn reuse(self: *Ai, conn: *Conn, arena: Allocator, buffer: []const u8) ?[]const u8 {
        if (self.waiter == null) return null;
        const io = conn.d.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.last.len <= buffer.len or !std.mem.startsWith(u8, self.last, buffer)) return null;
        return arena.dupe(u8, self.last[buffer.len..]) catch null;
    }

    fn remember(self: *Ai, conn: *Conn, buffer: []const u8, suffix: []const u8) void {
        const io = conn.d.io;
        const gpa = conn.d.gpa;
        const line = std.mem.concat(gpa, u8, &.{ buffer, suffix }) catch return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        gpa.free(self.last);
        self.last = line;
    }

    /// Stops everything and waits for it to end.
    pub fn close(self: *Ai, conn: *Conn) void {
        const io = conn.d.io;
        // Stop the waiter first, so no new request starts after this.
        if (self.waiter) |*w| w.cancel(io);
        if (self.call) |*c| c.cancel(io);
        // Requests we stopped earlier can still write to `last`.
        conn.reapers.cancel(io);
        if (self.want) |job| job.destroy();
        conn.d.gpa.free(self.last);
        self.* = .{};
    }

    /// Runs as long as the connection. Starts a request when the user stops typing.
    fn wait(self: *Ai, conn: *Conn) void {
        const io = conn.d.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const pause: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(conn.d.cfg.debounce_ms), .clock = .awake } };
        while (true) {
            // Sleep until a line wants the model.
            while (self.want == null) self.changed.wait(io, &self.mutex) catch return;
            if (!self.want.?.now) {
                // Every key press wakes us here and restarts the pause.
                if (self.changed.waitTimeout(io, &self.mutex, pause)) |_| {
                    continue;
                } else |err| switch (err) {
                    error.Canceled => return,
                    error.Timeout => {},
                }
            }
            const job = self.want orelse continue;
            self.want = null;
            self.call = io.concurrent(run, .{job}) catch blk: {
                job.destroy();
                break :blk null;
            };
        }
    }
};

/// Runs as its own task. A new key stops it.
fn run(job: *Job) void {
    const conn = job.conn;
    defer job.destroy();

    var arena_state = std.heap.ArenaAllocator.init(conn.d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const suffix = (if (job.commit) |spot|
        commitRest(job, arena, spot)
    else if (job.branch) |spot|
        branchRest(job, arena, spot)
    else
        lineRest(job, arena)) orelse return;
    conn.ai.remember(conn, job.buffer, suffix);
    var out: std.ArrayList(u8) = .empty;
    out.print(arena, "a\t{d}", .{job.seq}) catch return;
    wire.field(arena, &out, suffix) catch return;
    if (conn.d.cfg.tab == .word) wire.field(arena, &out, tab.text(arena, "", suffix, false, .{}) catch return) catch return;
    conn.sendLine(out.items);
}

fn lineRest(job: *Job, arena: Allocator) ?[]const u8 {
    const d = job.conn.d;
    const io = d.io;
    // Recent commands, as context. Copied, because the history can change.
    var recent: [5][]const u8 = undefined;
    const n = blk: {
        d.history_mutex.lock(io) catch return null;
        defer d.history_mutex.unlock(io);
        const n = d.history.recent(&recent);
        for (recent[0..n]) |*cmd| cmd.* = arena.dupe(u8, cmd.*) catch return null;
        break :blk n;
    };

    const user = prompt.userSuggest(arena, job.buffer, job.cwd, recent[0..n], job.around) catch return null;
    const about = if (d.cfg.project_notes) notes.read(arena, io, job.cwd, llm.hidesSecrets(d.cfg, job.provider)) catch return null else "";
    const text = prompt.withNotes(arena, about, user) catch return null;
    const answer = ask(d, job.provider, arena, prompt.systemSuggest(job.shell), text) orelse return null;
    return prompt.suffixFor(job.buffer, answer);
}

fn commitRest(job: *Job, arena: Allocator, spot: commit.Spot) ?[]const u8 {
    const typed = job.buffer[job.buffer.len - spot.typed_len ..];
    const answer = subjectFor(job.conn.d, job.provider, arena, job.cwd, spot.all, typed, false) orelse return null;
    return commit.suffix(arena, typed, spot.quote, answer) catch null;
}

fn branchRest(job: *Job, arena: Allocator, spot: branch.Spot) ?[]const u8 {
    const d = job.conn.d;
    const typed = job.buffer[job.buffer.len - spot.typed_len ..];
    const start = branch.subjectStart(arena, typed) catch return null;
    // The new branch takes all changes along, staged or not.
    const answer = subjectFor(d, job.provider, arena, job.cwd, true, start, false) orelse return null;
    const taken = menu.branchNames(arena, .{ .io = d.io, .cwd = job.cwd, .home = d.paths.home }) catch return null;
    return branch.suffix(arena, typed, answer, taken) catch null;
}

/// Runs as its own task, see `Ai.prepare`. Owns `cwd`.
fn writeAhead(d: *Daemon, provider: *const config.Provider, cwd: []u8, all: bool) void {
    defer d.gpa.free(cwd);
    var arena_state = std.heap.ArenaAllocator.init(d.gpa);
    defer arena_state.deinit();
    _ = subjectFor(d, provider, arena_state.allocator(), cwd, all, "", true);
}

/// The subject for the changes in `cwd`. It starts with `typed`.
/// Cached in `d.ready`, so the model isn't asked twice about the same changes.
fn subjectFor(
    d: *Daemon,
    provider: *const config.Provider,
    arena: Allocator,
    cwd: []const u8,
    all: bool,
    typed: []const u8,
    ahead: bool,
) ?[]const u8 {
    const io = d.io;
    const slot = d.ready.enter(io, d.gpa, cwd, all, ahead) catch return null;
    defer d.ready.leave(io, slot);

    const hide = llm.hidesSecrets(d.cfg, provider);
    const size: commit.Size = if (provider.isLocal()) .small else .large;
    const changes = (commit.changes(arena, d.gpa, io, cwd, all, size, hide) catch return null) orelse return null;
    const key = commit.keyOf(changes);
    if (slot.subject.len > 0) {
        if (slot.key != key) {
            // The changes are different now, so drop the old subject.
            d.ready.keep(io, d.gpa, slot, key, "");
        } else if (std.ascii.startsWithIgnoreCase(slot.subject, typed)) {
            return arena.dupe(u8, slot.subject) catch null;
        }
    }

    const with_type = commit.projectUsesTypes(d.gpa, io, cwd) catch return null;
    const rule = if (with_type) prompt.commit_with_type else prompt.commit_with_verb;
    const own = if (d.cfg.project_notes) notes.commitRules(arena, io, cwd, hide) catch return null else "";
    const own_rules = if (own.len > 0) std.fmt.allocPrint(arena, "{s}\n{s}\n", .{ prompt.commit_rules, own }) catch return null else "";
    const system = std.mem.concat(arena, u8, &.{
        prompt.system_commit,
        "\n",
        rule,
        "\n",
        own_rules,
        prompt.commit_order,
    }) catch return null;
    const user = prompt.userCommit(arena, changes, typed) catch return null;
    const answer = ask(d, provider, arena, system, user) orelse return null;
    // Only cache a full subject that we can show.
    if (typed.len == 0 and (commit.suffix(arena, "", '"', answer) catch null) != null) {
        d.ready.keep(io, d.gpa, slot, key, answer);
    }
    return answer;
}

/// The answer lives in `arena`. Null when there's none.
fn ask(d: *Daemon, provider: *const config.Provider, arena: Allocator, system: []const u8, user: []const u8) ?[]const u8 {
    var collector: llm.Collector = .{ .gpa = d.gpa, .limit = 2048 };
    defer collector.deinit();
    var diag: llm.Diag = .{};
    d.engine.generate(provider, .{
        .system = system,
        .messages = &.{.{ .role = .user, .content = user }},
        .max_tokens = 60,
        .fast = true,
        .start_timeout_ms = 8_000,
    }, collector.sink(), &diag) catch return null;
    return arena.dupe(u8, collector.list.items) catch null;
}
