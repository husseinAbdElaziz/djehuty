//! For the tests of the menu: a folder with files, and a few commands.

const std = @import("std");
const testing = std.testing;
const menu_mod = @import("../menu.zig");
const Menu = menu_mod.Menu;
const specs = @import("../specs.zig");
const TestDir = @import("../test_dir.zig").TestDir;

pub const test_specs = [_]specs.Cmd{
    .{ .name = "git", .desc = "Version control", .subs = &.{
        .{ .name = "status", .desc = "Show the working tree status" },
        .{ .name = "stash", .desc = "Stash changes" },
        .{ .name = "checkout", .desc = "Switch branches" },
        .{ .name = "push", .desc = "Send commits" },
        .{ .name = "add", .desc = "Stage files" },
        .{ .name = "commit", .desc = "Record changes", .opts = &.{
            .{ .names = &.{ "-m", "--message" }, .desc = "Commit message", .takes_arg = true },
            .{ .names = &.{"--amend"}, .desc = "Change the last commit" },
        } },
    } },
    .{ .name = "npm", .desc = "Node package manager", .subs = &.{.{ .name = "run", .desc = "Run a script" }} },
    .{ .name = "bun", .desc = "JavaScript runtime", .subs = &.{ .{ .name = "run", .desc = "Run a script" }, .{ .name = "install", .desc = "Install packages" } } },
};

pub const Fixture = struct {
    dir: TestDir,
    /// The folder the user is in, and also the home folder.
    root: []const u8,
    git_status: ?[]const u8 = null,

    pub fn init() !Fixture {
        const dir: TestDir = try .init();
        return .{ .dir = dir, .root = dir.root };
    }

    pub fn deinit(self: *Fixture) void {
        self.dir.deinit();
    }

    pub fn arena(self: *Fixture) std.mem.Allocator {
        return self.dir.arena.allocator();
    }

    pub fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.dir.write(path, data);
    }

    pub fn menu(self: *Fixture, buffer: []const u8) !Menu {
        return menu_mod.build(self.arena(), .{
            .git_status = self.git_status,
            .io = testing.io,
            .cwd = self.root,
            .home = self.root,
            .commands = &.{ "gawk", "git", "gzip", "ls" },
            .spec_list = &test_specs,
        }, buffer);
    }
};

pub fn expectTexts(m: Menu, want: []const []const u8) !void {
    var got: [menu_mod.max_items][]const u8 = undefined;
    for (m.items, 0..) |it, i| got[i] = it.text;
    try testing.expectEqualDeep(want, @as([]const []const u8, got[0..m.items.len]));
}
