//! Read and write the config file for the commands.

const std = @import("std");
const Io = std.Io;

const client = @import("../client.zig");
const config = @import("../config.zig");
const files = @import("../files.zig");
const Ctx = @import("ctx.zig").Ctx;

/// Null when there's no config file yet.
pub fn readText(ctx: *const Ctx) !?[]u8 {
    const path = ctx.paths.config_file;
    const text = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return ctx.fail("can't read {s}: {s}", .{ path, @errorName(err) }),
    };
    // Some Windows editors put this mark at the start of a file.
    return if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
}

/// Says where the text is wrong, after `before`.
fn parse(ctx: *const Ctx, text: []const u8, comptime before: []const u8) !config.Config {
    var diag: config.Diag = .{};
    return config.parse(ctx.arena, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidConfig => {
            const path = ctx.paths.config_file;
            if (diag.line > 0) return ctx.fail(before ++ "{s}:{d}: {s}", .{ path, diag.line, diag.message });
            return ctx.fail(before ++ "{s}: {s}", .{ path, diag.message });
        },
    };
}

pub fn load(ctx: *const Ctx) !*const config.Config {
    const cfg = try ctx.arena.create(config.Config);
    cfg.* = try parse(ctx, try readText(ctx) orelse "", "");
    return cfg;
}

fn write(ctx: *const Ctx, text: []const u8) !void {
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(ctx.io, ctx.paths.config_dir) catch |err|
        return ctx.fail("can't create {s}: {s}", .{ ctx.paths.config_dir, @errorName(err) });
    // The config can be a symlink into a dotfiles folder. Write to its target, so the link stays.
    const path: []const u8 = cwd.realPathFileAlloc(ctx.io, ctx.paths.config_file, ctx.arena) catch ctx.paths.config_file;
    // For example when the disk is full. The old config isn't touched.
    files.writePrivate(ctx.io, path, text, true) catch |err|
        return ctx.fail("can't write {s}: {s}", .{ path, @errorName(err) });
}

/// Fails when the result wouldn't parse.
pub fn update(ctx: *const Ctx, pairs: []const [2][]const u8) !void {
    var text: []const u8 = try readText(ctx) orelse config.default_text;
    for (pairs) |pair| text = try config.setValue(ctx.arena, text, pair[0], pair[1]);
    _ = try parse(ctx, text, "not saved. ");
    try write(ctx, text);
    // The daemon only reads the config at start, so stop it. The shell starts a new one.
    _ = client.stop(ctx.gpa, ctx.io, ctx.paths.socket) catch false;
}
