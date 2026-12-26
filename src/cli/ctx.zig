//! What every command gets: the terminal, the environment and the file paths.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;

const Paths = @import("../paths.zig").Paths;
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
        // The text may come from a model or a server: no escape codes on the terminal.
        if (std.fmt.allocPrint(self.arena, "djehuty: " ++ fmt ++ "\n", args)) |text| {
            self.err.writeAll(sanitize.inPlace(text)) catch {};
        } else |_| {}
        self.err.flush() catch {};
        return error.Reported;
    }

    pub fn print(self: *const Ctx, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(fmt, args);
    }

    /// The shell that called us. zsh when its plugin does not say.
    pub fn shell(self: *const Ctx) Shell {
        return Shell.of(self.env);
    }

    /// The first argument, or `default` when there is none.
    pub fn action(self: *const Ctx, default: []const u8) []const u8 {
        return if (self.args.len > 0) self.args[0] else default;
    }

    /// All arguments as one text. A leading "--" is dropped.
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
        return self.arena.dupe(u8, buf[0..n]) catch "";
    }

    /// Read one line from the user. Null at end of input.
    pub fn readLine(self: *const Ctx) !?[]const u8 {
        const line = self.in.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return self.fail("that line is too long", .{}),
            else => return err,
        } orelse return null;
        return try self.arena.dupe(u8, std.mem.trim(u8, line, " \t\r"));
    }

    /// Show a question and read the answer.
    pub fn ask(self: *const Ctx, comptime fmt: []const u8, args: anytype) !?[]const u8 {
        try self.out.print(fmt, args);
        try self.out.flush();
        return self.readLine();
    }

    /// Read a line without showing it on screen.
    pub fn readSecret(self: *const Ctx, label: []const u8) !?[]const u8 {
        const stdin = Io.File.stdin();
        if (!self.stdinIsTty()) return self.readLine();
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

    /// Everything piped into djehuty. Empty when stdin is the keyboard.
    pub fn readPiped(self: *const Ctx) ![]const u8 {
        if (self.stdinIsTty()) return "";
        return self.in.allocRemaining(self.arena, .limited(max_piped)) catch |err| switch (err) {
            error.StreamTooLong => self.fail("piped input is too big (limit 400 KB)", .{}),
            else => err,
        };
    }
};
