//! The model part of one connection.
//! The model is slow and costs power, so it is asked only after the user stopped typing.
//! One task per connection waits for that moment. A key press only wakes it up:
//! no task is started per key.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const config = @import("../config.zig");
const daemon = @import("../daemon.zig");
const llm = @import("../llm.zig");
const prompt = @import("../prompt.zig");
const wire = @import("../wire.zig");
const commit = @import("commit.zig");
const Conn = daemon.Conn;

/// One line that wants an answer from the model.
pub const Job = struct {
    conn: *Conn,
    provider: *const config.Provider,
    seq: u64,
    buffer: []u8,
    cwd: []u8,
    /// More about the folder, as ready-made prompt lines. Only for a model on this Mac.
    around: []u8,
    /// Set when the line is a commit message. Then the model reads the changes.
    commit: ?commit.Spot = null,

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
    /// The request to the model that runs now.
    call: ?Io.Future(void) = null,
    /// The last line the model gave, whole. Typing along with it needs no new request.
    last: []u8 = &.{},

    /// A key was pressed. `job` is what the new line wants from the model, null for nothing.
    pub fn set(self: *Ai, conn: *Conn, job: ?*Job) void {
        // No model was asked on this connection and none is wanted now.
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

    /// The rest of the line the model gave before, when the user is typing along with it.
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

    /// The connection ends. Stop everything, and wait until it has stopped.
    pub fn close(self: *Ai, conn: *Conn) void {
        const io = conn.d.io;
        // First the waiter: no new request starts after this.
        if (self.waiter) |*w| w.cancel(io);
        if (self.call) |*c| c.cancel(io);
        // Then the requests that were stopped before. They may still write to `last`.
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
            // Every key press wakes us here. Then the pause starts again.
            self.changed.waitTimeout(io, &self.mutex, pause) catch |err| switch (err) {
                error.Canceled => return,
                error.Timeout => {
                    const job = self.want orelse continue;
                    self.want = null;
                    self.call = io.concurrent(run, .{job}) catch blk: {
                        job.destroy();
                        break :blk null;
                    };
                },
            };
        }
    }
};

/// Ask the model to finish one line. Runs as its own task. A new key stops it.
fn run(job: *Job) void {
    const conn = job.conn;
    defer job.destroy();

    var arena_state = std.heap.ArenaAllocator.init(conn.d.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const suffix = (if (job.commit) |spot| commitRest(job, arena, spot) else lineRest(job, arena)) orelse return;
    conn.ai.remember(conn, job.buffer, suffix);
    var out: std.ArrayList(u8) = .empty;
    out.print(arena, "a\t{d}", .{job.seq}) catch return;
    wire.field(arena, &out, suffix) catch return;
    conn.sendLine(out.items);
}

/// The rest of a command line, as the model sees it.
fn lineRest(job: *Job, arena: Allocator) ?[]const u8 {
    const d = job.conn.d;
    const io = d.io;
    // The last commands give the model some context. Copy them: the history can change.
    var recent: [5][]const u8 = undefined;
    const n = blk: {
        d.history_mutex.lock(io) catch return null;
        defer d.history_mutex.unlock(io);
        const n = d.history.recent(&recent);
        for (recent[0..n]) |*cmd| cmd.* = arena.dupe(u8, cmd.*) catch return null;
        break :blk n;
    };

    const user = prompt.userSuggest(arena, job.buffer, job.cwd, recent[0..n], job.around) catch return null;
    const answer = ask(job, arena, prompt.system_suggest, user) orelse return null;
    return prompt.suffixFor(job.buffer, answer);
}

/// The rest of a commit message. The model reads what git is about to commit.
fn commitRest(job: *Job, arena: Allocator, spot: commit.Spot) ?[]const u8 {
    const d = job.conn.d;
    const changes = (commit.changes(arena, d.gpa, d.io, job.cwd, spot.all) catch return null) orelse return null;
    const with_type = commit.projectUsesTypes(d.gpa, d.io, job.cwd) catch return null;
    const rule = if (with_type) prompt.commit_with_type else prompt.commit_with_verb;
    const system = std.mem.concat(arena, u8, &.{ prompt.system_commit, "\n", rule, "\n", prompt.commit_order }) catch return null;
    const typed = job.buffer[job.buffer.len - spot.typed_len ..];
    const user = prompt.userCommit(arena, changes, typed) catch return null;
    const answer = ask(job, arena, system, user) orelse return null;
    return commit.suffix(arena, typed, spot.quote, answer) catch null;
}

/// One request to the model. The answer lives in `arena`. Null when there is none.
fn ask(job: *Job, arena: Allocator, system: []const u8, user: []const u8) ?[]const u8 {
    const d = job.conn.d;
    var collector: llm.Collector = .{ .gpa = d.gpa, .limit = 2048 };
    defer collector.deinit();
    var diag: llm.Diag = .{};
    d.engine.generate(job.provider, .{
        .system = system,
        .messages = &.{.{ .role = .user, .content = user }},
        .max_tokens = 60,
        .fast = true,
        .start_timeout_ms = 8_000,
    }, collector.sink(), &diag) catch return null;
    return arena.dupe(u8, collector.list.items) catch null;
}
