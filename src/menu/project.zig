//! Names from files around the user: ssh hosts, make targets, package.json scripts.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const List = base.List;
const Sources = base.Sources;
const extends = base.extends;
const readSmall = base.readSmall;
const isSafe = @import("shell_words.zig").isSafe;
const sanitize = @import("../sanitize.zig");

pub fn addSshHosts(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    const text = readSmall(arena, src.io, try std.fs.path.join(arena, &.{ src.home, ".ssh", "config" })) orelse return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var words = std.mem.tokenizeAny(u8, raw, " \t\r=");
        const key = words.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(key, "host")) continue;
        while (words.next()) |host| {
            // Patterns like "*.corp" are rules, not places to go.
            if (!isSafe(host)) continue;
            if (extends(host, partial)) try list.add(.{ .kind = .host, .text = host, .desc = "ssh host" });
        }
    }
}

pub fn addMakeTargets(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    if (src.cwd.len == 0) return;
    const text = readSmall(arena, src.io, try std.fs.path.join(arena, &.{ src.cwd, "Makefile" })) orelse
        readSmall(arena, src.io, try std.fs.path.join(arena, &.{ src.cwd, "makefile" })) orelse return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or !std.ascii.isAlphanumeric(line[0])) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        // "NAME := value" is a variable.
        if (colon + 1 < line.len and line[colon + 1] == '=') continue;
        const name = line[0..colon];
        if (!isSafe(name) or std.mem.indexOfAny(u8, name, "%=") != null) continue;
        if (extends(name, partial)) try list.add(.{ .kind = .script, .text = name, .desc = "make target" });
    }
}

pub fn addScripts(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    if (src.cwd.len == 0) return;
    const text = readSmall(arena, src.io, try std.fs.path.join(arena, &.{ src.cwd, "package.json" })) orelse return;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return;
    if (value != .object) return;
    const scripts = value.object.get("scripts") orelse return;
    if (scripts != .object) return;
    var it = scripts.object.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (!extends(name, partial)) continue;
        if (!isSafe(name)) continue;
        const body = if (kv.value_ptr.* == .string) kv.value_ptr.string else "";
        try list.add(.{ .kind = .script, .text = name, .desc = sanitize.cut(body, 60) });
    }
}
