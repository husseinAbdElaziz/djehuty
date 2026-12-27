//! What every command gets: the terminal, the environment and the file paths.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;

const Paths = @import("../paths.zig").Paths;
const platform = @import("../platform.zig");
const sanitize = @import("../sanitize.zig");
const Shell = @import("../shell.zig").Shell;

/// The error was already shown to the user.
pub const Reported = error{Reported};

const max_piped = 400 * 1024;

pub const Ctx = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const EnvMap,
    paths: Paths,
    out: *Io.Writer,
    err: *Io.Writer,
    in: *Io.Reader,
    /// Arguments after the command name.
    args: []const []const u8,

    pub fn fail(self: *const Ctx, comptime fmt: []const u8, args: anytype) Reported {
        self.out.flush() catch {};
        // The text can come from a model or a server, so remove escape codes.
        if (std.fmt.allocPrint(self.arena, "djehuty: " ++ fmt ++ "\n", args)) |text| {
            self.err.writeAll(sanitize.inPlace(text)) catch {};
        } else |_| {}
        self.err.flush() catch {};
        return error.Reported;
    }

    pub fn print(self: *const Ctx, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(fmt, args);
    }

    /// The shell that called us. zsh by default.
    pub fn shell(self: *const Ctx) Shell {
        return Shell.of(self.env);
    }

    pub fn action(self: *const Ctx, default: []const u8) []const u8 {
        return if (self.args.len > 0) self.args[0] else default;
    }

    /// Drops a leading "--".
    pub fn joinArgs(self: *const Ctx) ![]const u8 {
        var rest = self.args;
        if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) rest = rest[1..];
        return std.mem.join(self.arena, " ", rest);
    }

    pub fn stdinIsTty(self: *const Ctx) bool {
        return Io.File.stdin().isTty(self.io) catch false;
    }

    pub fn currentDir(self: *const Ctx) []const u8 {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = std.process.currentPath(self.io, &buf) catch return "";
        if (platform.is_windows) _ = platform.plainSlashes(buf[0..n]);
        return self.arena.dupe(u8, buf[0..n]) catch "";
    }

    /// Null at end of input.
    pub fn readLine(self: *const Ctx) !?[]const u8 {
        const line = self.in.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return self.fail("that line is too long", .{}),
            else => return err,
        } orelse return null;
        return try self.arena.dupe(u8, std.mem.trim(u8, line, " \t\r"));
    }

    pub fn ask(self: *const Ctx, comptime fmt: []const u8, args: anytype) !?[]const u8 {
        try self.out.print(fmt, args);
        try self.out.flush();
        return self.readLine();
    }

    /// Like `readLine`, but hides what you type.
    pub fn readSecret(self: *const Ctx, label: []const u8) !?[]const u8 {
        const stdin = Io.File.stdin();
        // Only the Mac stores keys, so nobody asks for one on Windows.
        if (platform.is_windows or !self.stdinIsTty()) return self.readLine();
        try self.out.writeAll(label);
        try self.out.flush();
        const original = try posix.tcgetattr(stdin.handle);
        var hidden = original;
        hidden.lflag.ECHO = false;
        try posix.tcsetattr(stdin.handle, .FLUSH, hidden);
        defer {
            posix.tcsetattr(stdin.handle, .FLUSH, original) catch {};
            self.out.writeByte('\n') catch {};
            self.out.flush() catch {};
        }
        return self.readLine();
    }

    /// Empty when stdin is the keyboard.
    pub fn readPiped(self: *const Ctx) ![]const u8 {
        if (self.stdinIsTty()) return "";
        return self.in.allocRemaining(self.arena, .limited(max_piped)) catch |err| switch (err) {
            error.StreamTooLong => self.fail("piped input is too big (limit 400 KB)", .{}),
            else => err,
        };
    }
};
