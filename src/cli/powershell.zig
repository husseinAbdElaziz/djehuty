//! `djehuty init` on Windows: print the PowerShell plugin, or run the setup.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const platform = @import("../platform.zig");
const plugin = @import("../plugin.zig");
const Shell = @import("../shell.zig").Shell;
const windows = @import("../windows.zig");
const config_file = @import("config_file.zig");
const Ctx = @import("ctx.zig").Ctx;
const settings = @import("settings.zig");
const setup = @import("setup.zig");

const old_or_missing = "PowerShell 7.4 or newer is needed. Install it: winget install Microsoft.PowerShell   Then run: djehuty init";

const PowerShell = struct {
    /// The profile file, where the plugin line goes.
    profile: []const u8,
    /// False when PowerShell refuses to run scripts, and the profile is one.
    runs_scripts: bool,
};

const ask = "[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); " ++
    "$PSVersionTable.PSVersion -ge [version]'7.4'; $PROFILE; (Get-ExecutionPolicy) -notin 'Restricted', 'AllSigned'";

/// Only PowerShell knows where its profile is, because the Documents folder can be in OneDrive.
fn find(ctx: *const Ctx) !PowerShell {
    const pwsh = try windows.findProgram(ctx.arena, ctx.io, ctx.env, "pwsh.exe") orelse return ctx.fail(old_or_missing, .{});
    const res = std.process.run(ctx.arena, ctx.io, .{
        .argv = &.{ pwsh, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", ask },
    }) catch |err| return ctx.fail("can't run {s}: {s}", .{ pwsh, @errorName(err) });
    return parse(res.stdout) orelse ctx.fail(old_or_missing, .{});
}

/// Reads the three lines that `find` asks for. Null when this PowerShell is too old.
pub fn parse(text: []const u8) ?PowerShell {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    if (!std.mem.eql(u8, lines.next() orelse "", "True")) return null;
    const profile = lines.next() orelse return null;
    return .{ .profile = profile, .runs_scripts = std.mem.eql(u8, lines.next() orelse "", "True") };
}

pub fn profilePath(ctx: *const Ctx) ![]const u8 {
    return (try find(ctx)).profile;
}

pub fn run(ctx: *const Ctx) !void {
    if (ctx.args.len > 0) {
        if (Shell.parse(ctx.args[0])) |shell| {
            // The plugin loads a DLL from the state folder, so write it first.
            plugin.write(ctx.io, &ctx.paths, ctx.gpa) catch {};
            return ctx.out.writeAll(plugin.script(shell));
        }
        return ctx.fail("on Windows only PowerShell is supported. Usage: djehuty init", .{});
    }
    const shell = try find(ctx);
    if (!ctx.stdinIsTty()) return ctx.fail("run 'djehuty init' in a terminal", .{});

    var pairs: setup.Pairs = .empty;
    const needs_key = try setup.askModel(ctx, &pairs) orelse return;
    if (needs_key.len > 0) {
        try setup.askKey(ctx, .powershell, needs_key);
    } else {
        try ctx.print("\n2/3  No API key needed.\n", .{});
    }

    try config_file.update(ctx, pairs.items);
    plugin.write(ctx.io, &ctx.paths, ctx.gpa) catch |err|
        return ctx.fail("can't write {s}: {s}", .{ ctx.paths.plugin_file, @errorName(err) });

    try askProfile(ctx, shell.profile);
    if (!shell.runs_scripts) {
        try ctx.print("\nPowerShell doesn't run scripts yet. Turn it on: Set-ExecutionPolicy -Scope CurrentUser RemoteSigned\n", .{});
    }
    try settings.printCloudNote(ctx);
    try ctx.print("\nDone. Config: {s}\nNext: open a new PowerShell 7 window (pwsh), then run: djehuty doctor\n", .{ctx.paths.config_file});
}

// Without LOCALAPPDATA the path would start at the top of the drive, where anyone can put a file.
const load_line = "if ($env:LOCALAPPDATA) { try { . \"$env:LOCALAPPDATA\\djehuty\\plugin.ps1\" } catch { djehuty init powershell | Out-String | Invoke-Expression } }\n";

/// Empty when PowerShell already finds djehuty.
fn pathLine(ctx: *const Ctx) ![]const u8 {
    if (try windows.findProgram(ctx.arena, ctx.io, ctx.env, "djehuty.exe") != null) return "";
    const dir = try std.process.executableDirPathAlloc(ctx.io, ctx.arena);
    // In single quotes, so PowerShell doesn't run anything in the path.
    return std.fmt.allocPrint(ctx.arena, "$env:Path += ';{s}'\n", .{try doubleQuotes(ctx.arena, dir)});
}

/// PowerShell also ends a text at a curly quote, so those are doubled too.
pub fn doubleQuotes(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out = text;
    for ([_][]const u8{ "'", "\u{2018}", "\u{2019}", "\u{201A}", "\u{201B}" }) |quote| {
        const twice = try std.mem.concat(arena, u8, &.{ quote, quote });
        out = try std.mem.replaceOwned(u8, arena, out, quote, twice);
    }
    return out;
}

/// Question 3: add the plugin line to the profile, and PATH if needed.
fn askProfile(ctx: *const Ctx, profile: []const u8) !void {
    const path_line = try pathLine(ctx);
    const loads_us = setup.rcLoadsUs(ctx, profile, .powershell);
    if (loads_us and (path_line.len == 0 or setup.rcHas(ctx, profile, path_line))) {
        return ctx.print("\n3/3  {s} already loads djehuty.\n", .{profile});
    }
    const lines = try std.mem.concat(ctx.arena, u8, &.{ path_line, if (loads_us) "" else load_line });
    const answer = try ctx.ask("\n3/3  Add djehuty to {s}? [Y/n]: ", .{profile}) orelse "n";
    if (answer.len > 0 and answer[0] != 'y' and answer[0] != 'Y') {
        return ctx.print("Skipped. Add this yourself:\n{s}", .{lines});
    }

    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(profile)) |dir| cwd.createDirPath(ctx.io, dir) catch {};
    const file = cwd.createFile(ctx.io, profile, .{ .truncate = false, .read = true }) catch |err|
        return ctx.fail("can't open {s}: {s}", .{ profile, @errorName(err) });
    defer file.close(ctx.io);
    // Old PowerShell can save it as UTF-16, and our UTF-8 text would break that file.
    var start: [2]u8 = undefined;
    const got = try file.readPositionalAll(ctx.io, &start, 0);
    if (got == 2 and (std.mem.eql(u8, &start, "\xFF\xFE") or std.mem.eql(u8, &start, "\xFE\xFF"))) {
        return ctx.print("That file is UTF-16, so nothing was changed. Add this yourself:\n{s}", .{lines});
    }
    const text = try std.mem.concat(ctx.arena, u8, &.{ "\n# djehuty: AI help in the terminal\n", lines });
    try file.writePositionalAll(ctx.io, text, try file.length(ctx.io));
    try ctx.print("Added.\n", .{});
}

test "what PowerShell says about itself" {
    if (!platform.is_windows) return error.SkipZigTest;
    const new = parse("True\r\nC:\\Users\\me\\Documents\\PowerShell\\p.ps1\r\nFalse\r\n").?;
    try testing.expectEqualStrings("C:\\Users\\me\\Documents\\PowerShell\\p.ps1", new.profile);
    try testing.expect(!new.runs_scripts);
    try testing.expect(parse("False\r\nC:\\p.ps1\r\nTrue\r\n") == null);
    try testing.expect(parse("") == null);
}

test "a quote in the install path can't end the PATH line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("C:\\Users\\O''Brien", try doubleQuotes(arena, "C:\\Users\\O'Brien"));
    // PowerShell reads a curly quote like a plain one.
    try testing.expectEqualStrings("O\u{2019}\u{2019};x;\u{2018}\u{2018}", try doubleQuotes(arena, "O\u{2019};x;\u{2018}"));
}
