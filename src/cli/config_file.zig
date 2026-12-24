//! Read and write the config file for the commands.

const std = @import("std");
const Io = std.Io;

const client = @import("../client.zig");
const config = @import("../config.zig");
const private_file = @import("../paths.zig").private_file;
const Ctx = @import("ctx.zig").Ctx;

/// The file as text. Null when there is no file yet.
pub fn readText(ctx: *const Ctx) !?[]u8 {
    const path = ctx.paths.config_file;
    return Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => ctx.fail("can not read {s}: {s}", .{ path, @errorName(err) }),
    };
}

pub fn load(ctx: *const Ctx) !*const config.Config {
    const text = try readText(ctx) orelse "";
    var diag: config.Diag = .{};
    const cfg = try ctx.arena.create(config.Config);
    cfg.* = config.parse(ctx.arena, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidConfig => {
            const path = ctx.paths.config_file;
            if (diag.line > 0) return ctx.fail("{s}:{d}: {s}", .{ path, diag.line, diag.message });
            return ctx.fail("{s}: {s}", .{ path, diag.message });
        },
    };
    return cfg;
}

fn write(ctx: *const Ctx, text: []const u8) !void {
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(ctx.io, ctx.paths.config_dir) catch |err|
        return ctx.fail("can not create {s}: {s}", .{ ctx.paths.config_dir, @errorName(err) });
    // The file can be a link into a dotfiles folder.
    // Write where it points, so the link stays.
    const path: []const u8 = cwd.realPathFileAlloc(ctx.io, ctx.paths.config_file, ctx.arena) catch ctx.paths.config_file;
    var file = cwd.createFileAtomic(ctx.io, path, .{ .replace = true, .permissions = private_file }) catch |err|
        return ctx.fail("can not write {s}: {s}", .{ path, @errorName(err) });
    defer file.deinit(ctx.io);
    var buf: [4096]u8 = undefined;
    var w = file.file.writer(ctx.io, &buf);
    // Disk full and the like. Say it: the old config is still in place.
    w.interface.writeAll(text) catch return ctx.fail("can not write {s}", .{path});
    w.interface.flush() catch return ctx.fail("can not write {s}", .{path});
    file.replace(ctx.io) catch |err| return ctx.fail("can not write {s}: {s}", .{ path, @errorName(err) });
}

/// Change keys in the config file. Refuses a result that does not parse.
pub fn update(ctx: *const Ctx, pairs: []const [2][]const u8) !void {
    var text: []const u8 = try readText(ctx) orelse config.default_text;
    for (pairs) |pair| text = try config.setValue(ctx.arena, text, pair[0], pair[1]);
    var diag: config.Diag = .{};
    _ = config.parse(ctx.arena, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidConfig => return ctx.fail("not saved: {s}", .{diag.message}),
    };
    try write(ctx, text);
    // The daemon reads the config at start. The shell starts a new one by itself.
    _ = client.stop(ctx.gpa, ctx.io, ctx.paths.socket) catch false;
}
