const std = @import("std");
const testing = std.testing;
const platform = @import("../platform.zig");
const Paths = @import("../paths.zig").Paths;
const Shell = @import("../shell.zig").Shell;
const Ctx = @import("ctx.zig").Ctx;
const setup = @import("setup.zig");

/// A user with an empty home folder.
const User = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    env: std.process.Environ.Map,
    home: []const u8,

    fn init(self: *User) !void {
        self.arena = .init(testing.allocator);
        self.tmp = testing.tmpDir(.{});
        self.env = .init(testing.allocator);
        self.home = try self.tmp.dir.realPathFileAlloc(testing.io, ".", self.arena.allocator());
        try self.env.put("HOME", self.home);
    }

    fn deinit(self: *User) void {
        self.env.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn ctx(self: *User) !Ctx {
        return .{
            .gpa = testing.allocator,
            .arena = self.arena.allocator(),
            .io = testing.io,
            .env = &self.env,
            .paths = try Paths.init(self.arena.allocator(), &self.env),
            .out = undefined,
            .err = undefined,
            .in = undefined,
            .args = &.{},
        };
    }
};

test "init sets up the login shell, and refuses one we do not support" {
    if (platform.is_windows) return error.SkipZigTest;
    var user: User = undefined;
    try user.init();
    defer user.deinit();
    const ctx = try user.ctx();

    // No SHELL set, so use the default of the system.
    try testing.expectEqual(@as(?Shell, if (platform.is_mac) .zsh else .bash), try setup.targetShell(&ctx));

    try user.env.put("SHELL", "/bin/zsh");
    try testing.expectEqual(@as(?Shell, .zsh), try setup.targetShell(&ctx));
    try user.env.put("SHELL", "/usr/bin/bash");
    try testing.expectEqual(@as(?Shell, .bash), try setup.targetShell(&ctx));
    try user.env.put("SHELL", "/usr/bin/fish");
    try testing.expectEqual(@as(?Shell, null), try setup.targetShell(&ctx));

    // zsh is already set up: keep it.
    try user.tmp.dir.writeFile(testing.io, .{ .sub_path = ".zshrc", .data = "eval \"$(djehuty init zsh)\"\n" });
    try testing.expectEqual(@as(?Shell, .zsh), try setup.targetShell(&ctx));
}

test "a bash that is too old is found" {
    if (platform.is_windows) return error.SkipZigTest;
    var user: User = undefined;
    try user.init();
    defer user.deinit();
    const ctx = try user.ctx();
    const arena = user.arena.allocator();

    // Each folder has a fake bash that only prints its version.
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{ .{ "3 2", "3.2" }, .{ "4 3", "4.3" }, .{ "4 4", null }, .{ "5 2", null }, .{ "?", null } }, 0..) |case, i| {
        const dir = try std.fmt.allocPrint(arena, "{d}", .{i});
        try user.tmp.dir.createDirPath(testing.io, dir);
        const file = try std.fs.path.join(arena, &.{ dir, "bash" });
        try user.tmp.dir.writeFile(testing.io, .{
            .sub_path = file,
            .data = try std.fmt.allocPrint(arena, "#!/bin/sh\necho '{s}'\n", .{case[0]}),
            .flags = .{ .permissions = @fromBackingInt(0o755) },
        });
        try user.env.put("SHELL", try std.fs.path.join(arena, &.{ user.home, file }));
        const got = try setup.oldBash(&ctx);
        if (case[1]) |want| try testing.expectEqualStrings(want, got.?) else try testing.expect(got == null);
    }

    // With zsh as login shell the bash version doesn't matter.
    try user.env.put("SHELL", "/bin/zsh");
    try testing.expect(try setup.oldBash(&ctx) == null);
}

test "init adds the PATH only when the shell can not find djehuty" {
    if (platform.is_windows) return error.SkipZigTest;
    var user: User = undefined;
    try user.init();
    defer user.deinit();
    const ctx = try user.ctx();
    const arena = user.arena.allocator();
    const bin = try std.fs.path.join(arena, &.{ user.home, ".local", "bin" });

    try user.env.put("PATH", bin);
    try testing.expectEqualStrings("export PATH=\"$HOME\"'/.local/bin':\"$PATH\"\n", try setup.pathLine(&ctx, bin));
    // The shell must not run anything in the path. And "/home/me2" isn't inside "/home/me".
    try testing.expectEqualStrings("export PATH='/a'\\''$(b)':\"$PATH\"\n", try setup.pathLine(&ctx, "/a'$(b)"));
    const other = try std.mem.concat(arena, u8, &.{ user.home, "2" });
    const want = try std.fmt.allocPrint(arena, "export PATH='{s}':\"$PATH\"\n", .{other});
    try testing.expectEqualStrings(want, try setup.pathLine(&ctx, other));

    try user.tmp.dir.createDirPath(testing.io, ".local/bin");
    try user.tmp.dir.writeFile(testing.io, .{
        .sub_path = ".local/bin/djehuty",
        .data = "",
        .flags = .{ .permissions = @fromBackingInt(0o755) },
    });
    try testing.expectEqualStrings("", try setup.pathLine(&ctx, bin));
}
