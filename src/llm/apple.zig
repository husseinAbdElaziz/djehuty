//! The Apple on-device model. Its API is Swift only, so we talk to a small program,
//! "djehuty-apple". We start it once and keep it warm. One JSON line per message, both ways.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;
const llm = @import("../llm.zig");
const platform = @import("../platform.zig");

pub const helper_name = "djehuty-apple";

/// Null when the helper isn't installed.
pub fn findHelper(arena: Allocator, io: Io, env: *const EnvMap) Allocator.Error!?[]const u8 {
    if (env.get("DJEHUTY_APPLE_HELPER")) |p| {
        if (p.len > 0 and exists(io, p)) return try arena.dupe(u8, p);
    }
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.process.executablePath(io, &buf) catch return null;
    const dir = std.fs.path.dirname(buf[0..n]) orelse return null;
    // Next to djehuty, or in ../libexec (Homebrew layout).
    const candidates = [_][]const []const u8{
        &.{ dir, helper_name },
        &.{ dir, "..", "libexec", helper_name },
    };
    for (candidates) |parts| {
        const path = try std.fs.path.join(arena, parts);
        if (exists(io, path)) return path;
    }
    return null;
}

fn exists(io: Io, path: []const u8) bool {
    if (!std.fs.path.isAbsolute(path)) return false;
    Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

pub const Line = struct {
    id: ?u32 = null,
    delta: ?[]const u8 = null,
    done: ?bool = null,
    @"error": ?[]const u8 = null,
    status: ?[]const u8 = null,
    reason: ?[]const u8 = null,
};

pub const Helper = struct {
    gpa: Allocator,
    io: Io,
    env: *const EnvMap,

    /// Only one request talks to the helper at a time.
    mutex: Io.Mutex = .init,
    child: ?std.process.Child = null,
    rbuf: []u8 = &.{},
    wbuf: [4096]u8 = undefined,
    reader: Io.File.Reader = undefined,
    writer: Io.File.Writer = undefined,
    next_id: u32 = 1,

    pub fn deinit(self: *Helper) void {
        self.stop();
        if (self.rbuf.len > 0) self.gpa.free(self.rbuf);
        self.rbuf = &.{};
    }

    fn stop(self: *Helper) void {
        if (self.child) |*child| child.kill(self.io);
        self.child = null;
    }

    fn ensure(self: *Helper, arena: Allocator, diag: *llm.Diag) !void {
        if (self.child != null) return;
        if (!platform.is_mac) {
            diag.set("apple: this model needs a Mac. Pick another one with: djehuty init", .{});
            return error.ProviderFailed;
        }
        const path = try findHelper(arena, self.io, self.env) orelse {
            diag.set("apple: the helper program '{s}' is missing. Reinstall djehuty.", .{helper_name});
            return error.ProviderFailed;
        };
        if (self.rbuf.len == 0) self.rbuf = try self.gpa.alloc(u8, 256 * 1024);
        self.child = std.process.spawn(self.io, .{
            .argv = &.{path},
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch |err| {
            diag.set("apple: can't start the helper: {s}", .{@errorName(err)});
            return error.ProviderFailed;
        };
        self.reader = self.child.?.stdout.?.readerStreaming(self.io, self.rbuf);
        self.writer = self.child.?.stdin.?.writerStreaming(self.io, &self.wbuf);
    }

    fn send(self: *Helper, value: anytype) !void {
        const w = &self.writer.interface;
        try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, w);
        try w.writeByte('\n');
        try w.flush();
    }

    /// When this is false, `diag` says why.
    pub fn available(self: *Helper, arena: Allocator, diag: *llm.Diag) !bool {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        try self.ensure(arena, diag);
        self.send(.{ .op = "status" }) catch |err| return self.broken(err, diag);
        while (true) {
            const line = try self.readLine(arena, diag);
            const status = line.status orelse continue;
            if (std.mem.eql(u8, status, "available")) return true;
            diag.set("apple: {s}", .{line.reason orelse "the model isn't available"});
            return false;
        }
    }

    pub fn generate(
        self: *Helper,
        arena: Allocator,
        req: llm.Request,
        sink: llm.Sink,
        diag: *llm.Diag,
    ) anyerror!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        try self.ensure(arena, diag);

        const id = self.next_id;
        self.next_id +%= 1;

        self.send(.{
            .op = "generate",
            .id = id,
            .system = req.system,
            .prompt = try flatten(arena, req.messages),
            .max_tokens = req.max_tokens,
            .temperature = @as(f64, 0.2),
        }) catch |err| {
            // The writer only says "failed", so get the real reason from it.
            const real = self.writer.err orelse return self.broken(err, diag);
            if (real != error.Canceled) return self.broken(real, diag);
            // There can be half a request in the pipe, so the next one needs a new helper.
            self.stop();
            return error.Canceled;
        };

        while (true) {
            const line = self.readLine(arena, diag) catch |err| {
                if (err == error.Canceled) {
                    // Its late lines still have the old id, so we skip them.
                    self.send(.{ .op = "cancel", .id = id }) catch self.stop();
                }
                return err;
            };
            if (line.id == null) {
                // The helper couldn't read our request at all.
                if (line.@"error") |msg| {
                    diag.set("apple: {s}", .{msg});
                    return error.ProviderFailed;
                }
                continue;
            }
            // From a request we already stopped.
            if (line.id.? != id) continue;
            if (line.@"error") |msg| {
                diag.set("apple: {s}", .{msg});
                return error.ProviderFailed;
            }
            if (line.delta) |text| sink.write(text) catch |err| {
                // Nobody reads the answer any more.
                self.send(.{ .op = "cancel", .id = id }) catch self.stop();
                return err;
            };
            if (line.done orelse false) return;
        }
    }

    fn readLine(self: *Helper, arena: Allocator, diag: *llm.Diag) !Line {
        while (true) {
            const raw = self.reader.interface.takeDelimiter('\n') catch |err| switch (err) {
                error.ReadFailed => {
                    const real = self.reader.err orelse error.ReadFailed;
                    if (real == error.Canceled) return error.Canceled;
                    return self.broken(real, diag);
                },
                error.StreamTooLong => return self.broken(err, diag),
            } orelse return self.broken(error.EndOfStream, diag);
            if (raw.len == 0) continue;
            return std.json.parseFromSliceLeaky(Line, arena, raw, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }) catch continue;
        }
    }

    /// The helper is gone or confused. Drop it; the next request starts a new one.
    fn broken(self: *Helper, err: anyerror, diag: *llm.Diag) error{ProviderFailed} {
        self.stop();
        diag.set("apple: the helper stopped ({s}). Try again.", .{@errorName(err)});
        return error.ProviderFailed;
    }
};

/// The on-device API takes one prompt, so a chat becomes a short script.
pub fn flatten(arena: Allocator, messages: []const llm.Message) Allocator.Error![]const u8 {
    if (messages.len == 1) return messages[0].content;
    var out: std.ArrayList(u8) = .empty;
    for (messages) |m| {
        try out.appendSlice(arena, if (m.role == .user) "User: " else "Assistant: ");
        try out.appendSlice(arena, m.content);
        try out.appendSlice(arena, "\n\n");
    }
    try out.appendSlice(arena, "Assistant:");
    return out.items;
}

test "flatten" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("hi", try flatten(arena, &.{.{ .role = .user, .content = "hi" }}));
    try std.testing.expectEqualStrings(
        "User: a\n\nAssistant: b\n\nUser: c\n\nAssistant:",
        try flatten(arena, &.{
            .{ .role = .user, .content = "a" },
            .{ .role = .assistant, .content = "b" },
            .{ .role = .user, .content = "c" },
        }),
    );
}

test "helper line parsing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const line = try std.json.parseFromSliceLeaky(Line, arena_state.allocator(), "{\"id\":3,\"delta\":\"ls\",\"new\":1}", .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(u32, 3), line.id.?);
    try std.testing.expectEqualStrings("ls", line.delta.?);
    try std.testing.expect(line.done == null);
}
