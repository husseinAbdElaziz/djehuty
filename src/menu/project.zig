//! Names from files around the user: ssh hosts, make targets, package.json scripts.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const base = @import("base.zig");
const List = base.List;
const Sources = base.Sources;
const shell_words = @import("../shell_words.zig");
const sanitize = @import("../sanitize.zig");
const Fixture = @import("fixture.zig").Fixture;
const expectTexts = @import("fixture.zig").expectTexts;

/// A name that needs no escaping and that the tool can't take for an option.
/// These files can come from a clone, and "ssh -oProxyCommand=..." runs a program.
fn isSafeName(name: []const u8) bool {
    return shell_words.isSafe(name) and !shell_words.looksLikeOption(name);
}

pub fn addSshHosts(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    const text = src.read(arena, try std.fs.path.join(arena, &.{ src.home, ".ssh", "config" })) orelse return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var words = std.mem.tokenizeAny(u8, raw, " \t\r=");
        const key = words.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(key, "host")) continue;
        while (words.next()) |host| {
            // Skip patterns like "*.corp".
            if (!isSafeName(host)) continue;
            if (list.fits(host, partial)) try list.add(.{ .kind = .host, .text = host, .desc = "ssh host" });
        }
    }
}

pub fn addMakeTargets(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    if (src.cwd.len == 0) return;
    const text = src.read(arena, try std.fs.path.join(arena, &.{ src.cwd, "Makefile" })) orelse
        src.read(arena, try std.fs.path.join(arena, &.{ src.cwd, "makefile" })) orelse return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or !std.ascii.isAlphanumeric(line[0])) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        // "NAME := value" is a variable.
        if (colon + 1 < line.len and line[colon + 1] == '=') continue;
        const name = line[0..colon];
        if (!isSafeName(name) or std.mem.indexOfAny(u8, name, "%=") != null) continue;
        if (list.fits(name, partial)) try list.add(.{ .kind = .script, .text = name, .desc = "make target" });
    }
}

pub fn addScripts(list: *List, src: Sources, partial: []const u8) Allocator.Error!void {
    const arena = list.arena;
    if (src.cwd.len == 0) return;
    const text = src.read(arena, try std.fs.path.join(arena, &.{ src.cwd, "package.json" })) orelse return;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return;
    if (value != .object) return;
    const scripts = value.object.get("scripts") orelse return;
    if (scripts != .object) return;
    var it = scripts.object.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (!list.fits(name, partial)) continue;
        if (!isSafeName(name)) continue;
        const body = if (kv.value_ptr.* == .string) kv.value_ptr.string else "";
        try list.add(.{ .kind = .script, .text = name, .desc = sanitize.cut(body, 60) });
    }
}

test "ssh hosts and make targets" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write(".ssh/config", "Host prod-db staging\n  HostName 10.0.0.1\nHost *.corp\n  User x\nhost=bastion\nHost -oProxyCommand\n");
    try f.write("Makefile", "CC := gcc\n.PHONY: all\nall: build\nbuild:\n\tgcc x.c\n%.o: %.c\n\tcc\ntest: build\n");
    try expectTexts(try f.menu("ssh "), &.{ "prod-db", "staging", "bastion" });
    try expectTexts(try f.menu("ssh pr"), &.{"prod-db"});
    try expectTexts(try f.menu("make "), &.{ "all", "build", "test" });
}

test "package.json scripts" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("package.json", "{\"scripts\":{\"build\":\"tsc -p .\",\"bad name\":\"x\",\"test\":\"vitest\"}}");
    const m = try f.menu("npm run ");
    try testing.expectEqualStrings("build", m.items[0].text);
    try testing.expectEqualStrings("tsc -p .", m.items[0].desc);
    try testing.expectEqualStrings("test", m.items[1].text);
    for (m.items) |it| try testing.expect(!std.mem.eql(u8, it.text, "bad name"));
    // After "run" only a script fits.
    try testing.expect(m.exact and !m.open);
    // "yarn build" runs a script too, but "yarn add" is yarn's own. We don't know all of those.
    const short = try f.menu("yarn ");
    try testing.expect(!short.exact and short.open);

    // bun runs a file too, so the files stay.
    try f.write("index.ts", "");
    try expectTexts(try f.menu("bun in"), &.{ "install", "index.ts" });
    const run = try f.menu("bun run ");
    try testing.expect(!run.exact and run.open);
    try expectTexts(try f.menu("bun run in"), &.{"index.ts"});
}
